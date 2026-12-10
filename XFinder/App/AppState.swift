import Foundation
import Combine
import AppKit
import SwiftUI
import os

/// Thread-safe locked wrapper around a value using os_unfair_lock.
final class Locked<T>: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var _val: T

    init(_ val: T) {
        self._val = val
    }

    var value: T {
        get {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return _val
        }
        set {
            os_unfair_lock_lock(&lock)
            _val = newValue
            os_unfair_lock_unlock(&lock)
        }
    }

    @discardableResult
    func mutate<R>(_ block: (inout T) -> R) -> R {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return block(&_val)
    }
}

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()

    private(set) var window: NSWindow?

    func showWindow(destination: SidebarDestination? = nil) {
        TranslateSelectionController.shared.dismiss()
        if let destination {
            AppState.shared.selection = destination
        }

        if let win = window {
            if win.isMiniaturized { win.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
            return
        }

        let rootView = RootView()
            .environment(ClipboardManager.shared)
            .environment(SystemMonitorManager.shared)
            .onAppear {
                PermissionManager.shared.updateStatuses()
            }

        let hosting = NSHostingController(rootView: rootView)
        // The default (`standardBounds`, measured = 7) makes the window follow SwiftUI's IDEAL size too: a page whose
        // scroll content reports a tall ideal height grew/shifted the whole split view (the 2026-10-14 "page jumps up"
        // bug). No sizing from SwiftUI at all; the window's minimum is set below, equal to RootView's own minimum.
        hosting.sizingOptions = []
        let win = NSWindow(contentViewController: hosting)
        win.title = "XFinder"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.setContentSize(NSSize(width: 900, height: 600))
        // Without `.minSize` in sizingOptions nothing else stops the window going below RootView's 900×600 minimum
        // (the 760×500 frame minimum that used to be here was always overridden by SwiftUI's).
        win.contentMinSize = NSSize(width: 900, height: 600)
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        self.window = win

        if win.isMiniaturized { win.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
    }

    func closeWindow() {
        window?.orderOut(nil)
    }

    // MARK: - NSWindowDelegate
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // D4: hiding the window does not remove the Library view from the hierarchy, so its
        // .onDisappear never fires — relock here or decrypted clips outlive "leaving the page".
        TranslateSelectionController.shared.dismiss()
        ClipboardLibraryStore.shared.relockAll()
        sender.orderOut(nil)
        return false
    }
}

@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    var selection: SidebarDestination = .dashboard
    /// The open tab of each tabbed row (row → tab; see `SidebarDestination.tabGroups`). Absent ⇒ the row's own tab.
    var openTab: [SidebarDestination: SidebarDestination] = [:]
    /// Set before navigating to `.features` to open it on the Quyền tab; the hub clears it on appear.
    var hubShowsPermissions = false
    /// Set before navigating to `.about` to open its bug-report preview (the menu's Trợ giúp ▸ Báo lỗi…); cleared there.
    var aboutShowsReport = false
    /// Set before navigating to `.about` to open the analytics preview (the one-time notice's "Xem dữ liệu…").
    var aboutShowsAnalytics = false
    var caffeineActive = false

    private init() {
        // Debug affordance: `-startPage <rawValue>` opens straight to a page,
        // so a specific screen can be inspected without clicking through.
        if let raw = UserDefaults.standard.string(forKey: "startPage"),
           let dest = SidebarDestination.resolveSettingsPage(raw) {
            select(dest)
        }
    }

    func navigate(to destination: SidebarDestination) {
        TranslateSelectionController.shared.dismiss()
        select(destination)
        // Unified Settings: route into Dynamic Island whenever Notch is enabled and the user is not
        // already working inside the detached standalone Settings window.
        let standaloneVisible = MainWindowController.shared.window?.isVisible == true
        if !standaloneVisible, NotchSurfaceController.shared.isNotchEnabled {
            NotchSurfaceController.shared.openUnifiedSettings(destination: destination)
        } else {
            bringMainWindowFront()
        }
    }

    /// Selects a destination without changing which Settings host (Dynamic Island vs standalone window) is visible.
    func selectDestination(_ destination: SidebarDestination) {
        TranslateSelectionController.shared.dismiss()
        select(destination)
    }

    /// Explicitly opens the detached standalone Settings window at the current selection (used for pop-out or
    /// when Dynamic Island is turned off).
    func openStandaloneSettingsWindow(destination: SidebarDestination? = nil) {
        if let destination { select(destination) }
        MainWindowController.shared.showWindow(destination: selection)
    }

    /// The tab a tabbed row shows.
    func tab(of row: SidebarDestination) -> SidebarDestination { openTab[row] ?? row }

    /// A tab (e.g. Mạng) selects its row ("Theo dõi hệ thống") and opens that tab.
    private func select(_ destination: SidebarDestination) {
        if destination.tabGroup != nil { openTab[destination.hostRow] = destination }
        selection = destination.hostRow
    }

    /// The app's real settings/browser window — NOT one of our floating panels.
    static func mainAppWindow() -> NSWindow? {
        MainWindowController.shared.window ?? NSApp.windows.first {
            !($0 is NSPanel) && $0.canBecomeMain && $0.contentView != nil
        }
    }

    func bringMainWindowFront() {
        let standaloneVisible = MainWindowController.shared.window?.isVisible == true
        if !standaloneVisible, NotchSurfaceController.shared.isNotchEnabled {
            NotchSurfaceController.shared.openUnifiedSettings(destination: selection)
        } else {
            MainWindowController.shared.showWindow(destination: selection)
        }
    }
}
