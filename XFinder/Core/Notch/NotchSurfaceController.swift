import AppKit
import AVFoundation
import Carbon
import LocalAuthentication
import NaturalLanguage
import Security
import SwiftUI
import ImageIO
import os

/// The Notch surface — one floating surface that lives at the notch (or the top centre of a screen
/// without one). Phase B1 hosts the file shelf (Khay thả); later phases add pages to it.
///
/// Three states, decided by the pure `NotchSurfaceMachine`: collapsed (nothing, or a count badge
/// while files are held), peek (strip under the notch) and expanded (the hub). Triggers:
/// * a FILE drag reaching the notch drag zone (`dropTray.notchDropEnabled`),
/// * a shake during a file drag — opens the hub at the pointer, ShakePin-style (`dropTray.shakeEnabled`),
/// * resting on the notch while files are held (`dropTray.hoverEnabled`),
/// * a click on the badge / peek strip, or `reveal()` from the Finder-extension URL.
///
/// Every drag-based path asks `NotchDragSession` whether THIS press is a file drag; the drag
/// pasteboard keeps old file types forever, so reading its types alone opened the tray for window
/// and text drags (measured — see that type).
///
/// Cost model: one global + one local NSEvent monitor (the mandatory pair — a global monitor goes
/// silent while any XFinder window is frontmost) that fire only on real pointer activity. The only
/// timers are one-shot work items (hover dwell, leave grace, shrink) alive while that state is
/// live. No polling. Feature off ⇒ no monitors, no panel, nothing on screen.
@MainActor
@Observable
final class NotchSurfaceController {
    static let shared = NotchSurfaceController()
    private static let perfLog = Logger(subsystem: "com.xfinder.app", category: "perf")
    private var loggedFirstIslandOpen = false

    /// SwiftUI-facing state; the view reads this, never the machine.
    let model = NotchSurfaceModel()
    private(set) var state: NotchSurfaceMachine.State = .collapsed
    /// Global Toggle Notch Carbon hotkey live state (observable by Phím tắt & Giao diện notch views).
    private(set) var isRecordingToggleHotkey = false
    private(set) var toggleHotkeyLabel: String =
        UserDefaults.standard.string(forKey: "notch.toggleHotkeyLabel") ?? "⌥Space"

    @ObservationIgnored private var openedViaHotkey = false
    @ObservationIgnored private var toggleHotKeyRef: EventHotKeyRef?
    @ObservationIgnored private var toggleCarbonHandler: EventHandlerRef?
    @ObservationIgnored private var toggleRecordMonitor: Any?

    private var machine = NotchSurfaceMachine.Machine()
    private var panel: SurfacePanel?
    private var detailPanel: NSPanel?
    private var monitors: [Any] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private struct FullscreenInspection {
        var frontmostPID: Int32?
        var fullscreenOwnerPID: Int32?
    }
    private var fullscreenInspections: [UInt32: FullscreenInspection] = [:]
    /// The screen the open surface is on; set when it opens, kept until it collapses.
    private var surfaceScreen: NSScreen?
    /// User-selected owner for the single notch surface. Unknown values are treated as automatic.
    private var displayTargetRaw: String { UserDefaults.standard.string(forKey: "notch.displayTarget") ?? "automatic" }
    /// A CGDirectDisplayID persisted as an integer; zero means no explicit screen has been selected.
    private var selectedDisplayID: UInt32? {
        let value = UserDefaults.standard.integer(forKey: "notch.displayTargetID")
        guard value > 0, let displayID = UInt32(exactly: value) else { return nil }
        return displayID
    }
    /// Where the pointer was when a shake opened the tray (the pointer anchor's reference point).
    private var shakePoint: CGPoint = .zero
    /// The anchor the panel is currently drawn at; an anchor change jumps instead of animating.
    private var renderedAnchor: NotchSurfaceMachine.Anchor = .notch
    private var renderedDisplayID: UInt32?
    private var isSystemSleeping = false

    // Drag / shake tracking — only populated while the left button is down.
    private var dragSession = NotchDragSession(currentChangeCount: NSPasteboard(name: .drag).changeCount)
    private var lastIdleDragChangeCount: Int = NSPasteboard(name: .drag).changeCount
    private var dragSensorPanel: NSPanel?
    private var samples: [(point: CGPoint, time: Date)] = []
    private var isDragOutActive = false
    private var isDropTargeted = false
    private var isDropImporting = false
    // Hover / leave tracking.
    private var zoneEnteredAt: Date?
    private var leftAt: Date?
    private var dwellWork: DispatchWorkItem?
    private var graceWork: DispatchWorkItem?

    private init() {
        machine.itemCount = DropTrayStore.shared.items.count
        NotchMessageModel.shared.onShowNotice = { [weak self] payload in
            self?.showLocalMessage(payload)
        }
        NotchMessageModel.shared.onDismissNotice = { [weak self] id in
            self?.dismissLocalMessage(id: id)
        }
        let feedback = NotchFeedbackModel.shared
        feedback.onCopyText = { text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        feedback.onOpenIssuesPage = { NSWorkspace.shared.open($0) }
        feedback.onOpenDiagnostics = { [weak self] in
            self?.openUnifiedSettings(destination: .about)
            return true
        }
        DropTrayStore.shared.onItemsChanged = { [weak self] count in
            self?.dispatch(.itemsChanged(count: count))
        }
    }

    // MARK: Settings (read at point of use — canonical form, see FeatureKeyDefaultsTests)

    private var enabled: Bool {
        UserDefaults.standard.object(forKey: "dropTray.notchEnabled") as? Bool ?? true
    }
    /// Global hotkey to toggle Notch / Dynamic Island from any app (default on: ⌥Space, Carbon — zero permissions).
    var toggleHotkeyEnabled: Bool {
        UserDefaults.standard.object(forKey: "notch.toggleHotkeyEnabled") as? Bool ?? true
    }
    /// Resting on the notch while files are held peeks them.
    private var hoverEnabled: Bool {
        UserDefaults.standard.object(forKey: "dropTray.hoverEnabled") as? Bool ?? true
    }
    /// Dragging files into the notch opens the hub there.
    private var notchDropEnabled: Bool {
        UserDefaults.standard.object(forKey: "dropTray.notchDropEnabled") as? Bool ?? true
    }
    /// B5: resting on the notch with NO files held opens the clipboard page. Off by default.
    /// N2 — the ONE reader of `notch.hoverOpens` (what a dwelt hover opens). The D1 Bool it replaces is migrated
    /// once in `applySettings()`.
    private var hoverOpensRaw: String { UserDefaults.standard.string(forKey: "notch.hoverOpens") ?? "peek" }
    /// Deliberate opens use their own preference; explicit page intents continue to bypass it.
    private var clickOpensRaw: String { UserDefaults.standard.string(forKey: "notch.clickOpens") ?? "files" }
    /// The hub page that was open last, for `NotchHoverOpen.lastPage`.
    private var lastHubPage: NotchSurfaceMachine.Page?
    /// B7: keep the surface out of screenshots, recordings and screen sharing (`NSWindow.sharingType = .none`;
    /// measured as `kCGWindowSharingState = 0`). OFF by default since 2026-10-14: the owner could not screenshot
    /// the notch; hiding it is an opt-in for people who share their screen.
    private var hideFromCapture: Bool {
        UserDefaults.standard.object(forKey: "notch.hideFromCapture") as? Bool ?? false
    }
    /// B7: on a screen without a notch, draw the collapsed state as a pill under the menu bar.
    private var pillOnPlainScreens: Bool {
        UserDefaults.standard.object(forKey: "notch.pillOnPlainScreens") as? Bool ?? true
    }
    /// B7: "fast" | "medium" | "slow" — how long the pointer must rest before a hover counts.
    private var hoverSpeed: String {
        UserDefaults.standard.string(forKey: "notch.hoverSpeed") ?? "medium"
    }
    /// Fullscreen policy is best-effort and defaults to the existing always-visible behavior.
    private var fullscreenVisibilityRaw: String {
        UserDefaults.standard.string(forKey: "notch.fullscreenVisibility") ?? "show"
    }
    /// Shaking a file drag opens the hub at the pointer.
    private var shakeEnabled: Bool {
        UserDefaults.standard.object(forKey: "dropTray.shakeEnabled") as? Bool ?? true
    }
    /// "low" | "medium" | "high" — how many reversals a shake needs.
    private var reversalsNeeded: Int {
        switch UserDefaults.standard.string(forKey: "dropTray.shakeSensitivity") ?? "medium" {
        case "low": return 6
        case "high": return 3
        default: return 4
        }
    }
    private var settings: NotchSurfaceMachine.Settings {
        let visible = model.tabCatalog.visibleDestinations(availability: destinationAvailability)
        return NotchSurfaceMachine.Settings(enabled: enabled, hoverToPeek: hoverEnabled, hoverOpens: NotchHoverOpen.parse(hoverOpensRaw),
                                     agentNeedsYou: model.agentsNeedingYou > 0, lastPage: lastHubPage,
                                     shownPages: model.tabCatalog.visibleLegacyPages(availability: destinationAvailability),
                                     allDestinationsHidden: visible.isEmpty,
                                     nowPlayingActive: NowPlayingMonitor.shared.hasTrack,
                                     activityHoldsHover: !(model.activity?.buttons.isEmpty ?? true),
                                     composing: model.isEditingDashboard || model.extraModule == .sections || model.agentReplyTarget != nil || model.newWindowlessOpen || (model.extraModule == .weather && model.isSearchingWeatherCity) || (model.extraModule == .stocks && model.isSearchingStock) || (model.extraModule == .reminders && (model.isCreatingReminder || remindersViewModel?.isRequestingAccess == true)) || (model.extraModule == .teleprompter && model.isEditingTeleprompter) || ([.notes, .units, .scratchpad, .emoji, .links].contains(model.extraModule) && model.isEditingUtility) || (model.extraModule == .websiteAnalytics && websiteAnalyticsViewModel?.isShowingConfiguration == true) || (model.extraModule == .message && NotchMessageModel.shared.isComposing) || (model.extraModule == .feedback && NotchFeedbackModel.shared.isComposing) || (model.extraModule == .localChat && (NotchLocalChatModel.shared.isComposing || NotchLocalChatModel.shared.isGenerating)) || (model.extraModule == .todos && model.todos?.isComposing == true) || (model.extraModule == .imageConvert && (model.imageConvert?.state.isRunning == true || model.imageConvert?.isPickingFiles == true)),
                                     dragging: (NSEvent.pressedMouseButtons & 1 == 1) || isDragOutActive || isDropTargeted || isDropImporting,
                                     pinned: model.isPinned,
                                     hotkeyOpened: openedViaHotkey,
                                     agentEdgeHover: agentEdgeHover, pointerOnAgentEdge: pointerOnAgentEdge,
                                     dragIntoNotchOpens: notchDropEnabled, shakeOpens: shakeEnabled,
                                     hoverDwell: NotchSurfaceMachine.Settings.hoverDwell(forSpeed: hoverSpeed))
    }

    /// Independent dual-wing projection rendered on the collapsed Dynamic Island / external pill so live
    /// AI Agents status on the left wing stays visible alongside Focus Timer / Music on the right wing.
    private var collapsedProjection: NotchCollapsedSignal.WingProjection {
        let visibleSet = Set(model.tabCatalog.visibleDestinations(availability: destinationAvailability))
        let badge = clockSuite.collapsedBadge(at: Date())
        return NotchCollapsedSignal.dualWingProjection(
            itemCount: machine.itemCount,
            timerActive: badge != nil,
            timerPaused: badge?.isPaused == true,
            nowPlayingActive: NowPlayingMonitor.shared.hasTrack,
            nowPlayingPlaying: model.nowPlaying?.playing == true,
            agentActive: model.agentActive,
            agentBusy: model.agentBusy,
            agentsNeedingYou: model.agentsNeedingYou,
            agentCount: model.agentCount,
            agentKindCount: model.agentKindCount,
            visibleDestinations: visibleSet
        )
    }

    /// P10 — the ONE reader of `notch.agentEdgeHover` (OneNotch's "AI edge": point at the agent wing to open the agents).
    private var agentEdgeHover: Bool { UserDefaults.standard.object(forKey: "notch.agentEdgeHover") as? Bool ?? true }
    /// P10 — set on every pointer tick, read by the machine through `settings`.
    private var pointerOnAgentEdge = false

    /// D1 #44 — the ONE reader of `notch.pages` (order + visibility, a comma list; kept as legacy migration input).
    private var pageOrderRaw: String { UserDefaults.standard.string(forKey: "notch.pages") ?? "files,clipboard,nowPlaying,agents,calendar,timer,aiUsage" }
    /// XF-ISLAND-C — the ONE reader of `notch.tabCatalog.v1` (unified ordered visibility for legacy + extra modules).
    private var tabCatalogRaw: String { UserDefaults.standard.string(forKey: "notch.tabCatalog.v1") ?? "" }
    /// XF-ISLAND-OPTION-A — the ONE reader of `notch.pinnedTools.v1` (separate from `notch.tabCatalog.v1`).
    private var pinnedToolsRaw: String? { UserDefaults.standard.string(forKey: NotchToolsDirectoryRules.pinnedStorageKey) }
    /// User-configurable wide bar slot cap (`notch.maxPinnedSlots.v1`, clamped to 4…20, default 12).
    private var maxPinnedSlotsRaw: Int? { UserDefaults.standard.object(forKey: NotchToolsDirectoryRules.maxPinnedSlotsStorageKey) as? Int }
    /// D1 #47 — the ONE reader of `notch.accent`.
    private var accentName: String { UserDefaults.standard.string(forKey: "notch.accent") ?? "system" }
    /// For the ⌘⇧V router: a hidden clipboard tab means the hotkey falls back to the floating shelf.
    var showsClipboardPage: Bool { model.tabCatalog.isEnabled(.clipboard) }

    /// Live runtime readiness for every destination (decoupled from user enable/disable preference).
    var destinationAvailability: NotchDestinationAvailability {
        NotchDestinationAvailability(
            nowPlayingReady: model.tabCatalog.isEnabled(.nowPlaying)
                ? (model.nowPlayingAvailability != .off)
                : NowPlayingMonitor.shared.enabled,
            agentsReady: model.agentsEnabled,
            calendarReady: model.calendarEnabled,
            weatherConfigured: isWeatherAvailable,
            stocksConfigured: isStocksAvailable,
            revenueConfigured: isRevenueAvailable
        )
    }

    private func resolvedCatalog() -> NotchTabCatalogState {
        let rawCatalog = tabCatalogRaw
        let legacyRaw = UserDefaults.standard.string(forKey: NotchPages.key)
        return NotchDestinationCatalog.parse(
            catalogRaw: rawCatalog.isEmpty ? nil : rawCatalog,
            legacyPagesRaw: legacyRaw
        )
    }

    private func activeDestinationID() -> NotchDestinationID? {
        if let extra = machine.activeExtra {
            return NotchDestinationID(extra: extra)
        }
        if case .expanded(let page) = machine.state {
            return NotchDestinationID(page: page)
        }
        return nil
    }

    private func reconcileActiveDestinationIfNeeded() {
        let avail = destinationAvailability
        model.destinationAvailability = avail
        guard case .expanded = machine.state else { return }
        if machine.activeExtra == .sections || machine.activeExtra == .settings { return }
        let current = activeDestinationID() ?? .files
        let stillOpenable = model.tabCatalog.isOpenable(current, availability: avail)
        if !stillOpenable || (machine.showingAllHiddenRecovery && !model.tabCatalog.visibleDestinations(availability: avail).isEmpty) {
            let fallbackID = model.tabCatalog.fallbackDestination(from: current, availability: avail)
            dispatch(.reconcileVisibility(fallback: fallbackID?.destination, allowAllHiddenRecovery: true))
        }
    }

    /// Whether Dynamic Island is enabled in user preferences (read by `AppState.navigate`).
    var isNotchEnabled: Bool { enabled }

    func openNotchSettings() {
        openUnifiedSettings(destination: .notchInterface)
    }

    private var notchSettingsReturnDestination: NotchDestinationID?
    private var sectionsReturnDestination: NotchDestinationID?
    private var modalWindowObservers: [NSObjectProtocol] = []

    func refreshPinnedTools() {
        model.pinnedToolIDs = NotchToolsDirectoryRules.resolvedPinned(
            raw: pinnedToolsRaw,
            catalog: model.tabCatalog,
            availability: destinationAvailability
        )
    }

    func togglePinnedTool(_ id: NotchDestinationID) {
        let updated = NotchToolsDirectoryRules.togglingPin(id, in: model.pinnedToolIDs)
        setPinnedTools(updated)
    }

    func movePinnedTool(_ id: NotchDestinationID, by delta: Int) {
        let updated = NotchToolsDirectoryRules.movingPin(id, by: delta, in: model.pinnedToolIDs)
        setPinnedTools(updated)
    }

    func movePinnedTool(_ id: NotchDestinationID, to target: NotchDestinationID) {
        let updated = NotchToolsDirectoryRules.movingPin(id, to: target, in: model.pinnedToolIDs)
        guard updated != model.pinnedToolIDs else { return }
        setPinnedTools(updated)
    }

    func setPinnedTools(_ ids: [NotchDestinationID]) {
        let serialized = NotchToolsDirectoryRules.serializePinned(ids)
        UserDefaults.standard.set(serialized, forKey: NotchToolsDirectoryRules.pinnedStorageKey)
        model.pinnedToolIDs = NotchToolsDirectoryRules.parsePinned(serialized) ?? []
        render()
    }

    func setMaxPinnedSlots(_ count: Int) {
        let clamped = NotchToolsDirectoryRules.clampedWidePinnedSlots(count)
        UserDefaults.standard.set(clamped, forKey: NotchToolsDirectoryRules.maxPinnedSlotsStorageKey)
        model.maxPinnedSlots = clamped
        render()
    }

    func openInlineNotchSettings(showStocks: Bool = false, section: String? = nil) {
        let dest: SidebarDestination = {
            if showStocks || section == "stocks" { return .stocks }
            if section == "revenue" { return .revenue }
            if section == "websiteAnalytics" { return .websiteAnalytics }
            if section == "about" { return .about }
            return .notchInterface
        }()
        let notchSub: String? = (dest == .notchInterface) ? section : nil
        openUnifiedSettings(destination: dest, notchSection: notchSub)
    }

    /// Unified Settings hub hosted directly inside Dynamic Island (falls back to the standalone window only
    /// when Dynamic Island itself is disabled so the user can never be locked out).
    func openUnifiedSettings(destination: SidebarDestination? = nil, notchSection: String? = nil) {
        let target = destination ?? AppState.shared.selection
        guard enabled else {
            AppState.shared.openStandaloneSettingsWindow(destination: target)
            return
        }
        AppState.shared.selectDestination(target)
        model.inlineSettingsShowsStocks = (target == .stocks)
        model.inlineSettingsInitialSection = notchSection
        if machine.activeExtra != .settings {
            notchSettingsReturnDestination = machine.showingAllHiddenRecovery ? nil : activeDestinationID()
            dispatch(.openExtra(.settings))
        } else {
            render()
        }
        openedViaHotkey = false
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        syncPanelLevelForModals()
    }

    /// Surfaces Dynamic Island cleanly when clicking the Dock icon or reopening XFinder while running.
    func revealFromDockReopen() {
        guard enabled else {
            AppState.shared.openStandaloneSettingsWindow()
            return
        }
        if case .expanded = machine.state {
            panel?.makeKeyAndOrderFront(nil)
            return
        }
        openedViaHotkey = true
        leftAt = nil; graceWork?.cancel(); graceWork = nil
        if model.tabCatalog.isEnabled(.home) {
            reveal(destination: .home)
        } else {
            reveal(destination: nil)
        }
    }

    /// Escape hatch: detaches the current Unified Settings page into the standalone resizable macOS window.
    func popOutSettingsToWindow() {
        let current = AppState.shared.selection
        dismiss()
        AppState.shared.openStandaloneSettingsWindow(destination: current)
    }

    /// True whenever an AppKit modal (`NSOpenPanel`, `NSSavePanel`, alert) or sheet is active.
    private var hasActiveModalOrSheet: Bool {
        if NSApp.modalWindow != nil || panel?.attachedSheet != nil { return true }
        return NSApp.windows.contains { win in
            win.isVisible && (win is NSOpenPanel || win is NSSavePanel || win.isSheet)
        }
    }

    /// Steps the `.statusBar` Notch panel down to `.floating` while a modal/file-picker/sheet is open
    /// so macOS `NSOpenPanel` (`.modalPanel` level) never slides behind Dynamic Island Unified Settings,
    /// then restores `.statusBar` as soon as the modal closes.
    private func syncPanelLevelForModals() {
        guard let panel else { return }
        let shouldYield = (machine.activeExtra == .settings) && hasActiveModalOrSheet
        let desiredLevel: NSWindow.Level = shouldYield ? .floating : .statusBar
        if panel.level != desiredLevel {
            panel.level = desiredLevel
        }
    }

    func returnFromInlineNotchSettings() {
        guard machine.activeExtra == .settings else { return }
        let available = destinationAvailability
        let destination = notchSettingsReturnDestination.flatMap {
            model.tabCatalog.fallbackDestination(from: $0, availability: available)
        } ?? model.tabCatalog.visibleDestinations(availability: available).first
        if let destination { openResolvedDestination(destination) }
        else { dispatch(.openAllHiddenRecovery) }
    }

    func commitNotchCatalog(_ catalog: NotchTabCatalogState) {
        let defaults = UserDefaults.standard
        let legacy = catalog.enabledLegacyPages
        if !legacy.isEmpty { defaults.set(NotchPages.serialize(legacy), forKey: NotchPages.key) }
        defaults.set(NotchDestinationCatalog.serialize(catalog), forKey: "notch.tabCatalog.v1")
        applySettings()
    }

    func displayScale(for id: UInt32) -> NotchDisplayScale {
        let saved = UserDefaults.standard.dictionary(forKey: "notch.displayScale.v1")
        return (saved?[String(id)] as? String).flatMap(NotchDisplayScale.init(rawValue:)) ?? .regular
    }

    func setDisplayScale(_ scale: NotchDisplayScale, for id: UInt32) {
        let defaults = UserDefaults.standard
        var saved = defaults.dictionary(forKey: "notch.displayScale.v1") ?? [:]
        saved[String(id)] = scale.rawValue
        defaults.set(saved, forKey: "notch.displayScale.v1")
        render()
    }

    func applySettings() {
        fullscreenInspections.removeAll()
        // N2 migration: a D1 user who turned "hover opens the clipboard" on keeps that behaviour under the new key.
        let d = UserDefaults.standard
        if d.string(forKey: NotchHoverOpen.key) == nil, d.object(forKey: NotchHoverOpen.legacyKey) as? Bool == true {
            d.set(NotchHoverOpen.migrated(raw: nil, legacyClipboard: true).rawValue, forKey: NotchHoverOpen.key)
        }
        if enabled {
            start()
            panel?.sharingType = hideFromCapture ? .none : .readOnly   // B7, live
            model.pillOnPlainScreens = pillOnPlainScreens
            let catalog = resolvedCatalog()
            if model.tabCatalog.isEnabled(.teleprompter) != catalog.isEnabled(.teleprompter) {
                if catalog.isEnabled(.teleprompter) {
                    NotchTeleprompterController.shared.handleTabEnabled()
                } else {
                    NotchTeleprompterController.shared.handleTabDisabled()
                }
            }
            if model.tabCatalog.isEnabled(.sounds) != catalog.isEnabled(.sounds) {
                NotchSoundsEngine.shared.applyTabVisibility(isEnabled: catalog.isEnabled(.sounds))
            }
            if model.tabCatalog.isEnabled(.capture), !catalog.isEnabled(.capture) {
                NotchCaptureHandoffCoordinator.shared.cancelInFlight()
            }
            if model.tabCatalog.isEnabled(.localChat), !catalog.isEnabled(.localChat) {
                NotchLocalChatModel.shared.handleTabDisabled()
            }
            if model.tabCatalog.isEnabled(.message), !catalog.isEnabled(.message) {
                NotchMessageModel.shared.handleTabDisabled()
            }
            if model.tabCatalog.isEnabled(.feedback), !catalog.isEnabled(.feedback) {
                NotchFeedbackModel.shared.handleTabDisabled()
            }
            if model.tabCatalog.isEnabled(.websiteAnalytics) != catalog.isEnabled(.websiteAnalytics) {
                websiteAnalyticsViewModel?.setDestinationEnabled(catalog.isEnabled(.websiteAnalytics))
            }
            model.tabCatalog = catalog
            model.pages = catalog.enabledLegacyPages
            model.maxPinnedSlots = NotchToolsDirectoryRules.clampedWidePinnedSlots(maxPinnedSlotsRaw)
            model.timerDraftMinutes = timerDraftMinutes          // P2: the Hẹn giờ page's idle minutes
            model.accent = NotchAccent.rgb(named: accentName).map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
            // Gate background monitors on BOTH master switch and catalog tab enablement so disabled
            // extensions consume zero child processes (NowPlaying perl helper ~18 MB), zero timers,
            // and zero EventKit / FSEvent observers.
            NowPlayingMonitor.shared.applySettings(underMaster: catalog.isEnabled(.nowPlaying))
            AgentSessionMonitor.shared.applySettings(underMaster: catalog.isEnabled(.agents) || catalog.isEnabled(.aiUsage))
            CalendarGlanceMonitor.shared.applySettings(underMaster: catalog.isEnabled(.calendar))
            if catalog.isEnabled(.appUsage) {
                LocalAppUsageTracker.shared.startIfEnabled()
            } else {
                LocalAppUsageTracker.shared.shutdown()
            }
            releaseDisabledTabModels(catalog: catalog)
            model.calendarEnabled = CalendarGlanceMonitor.shared.isEnabled
            calendarChanged()
            model.agentsEnabled = AgentSessionMonitor.shared.isEnabled
            model.agents = AgentSessionMonitor.shared.sessions
            refreshAgentHookStatus()
            syncRevenueFromSavedAccounts()
            model.destinationAvailability = destinationAvailability
            loadDashboardState()
            refreshPinnedTools()
            reconcileActiveDestinationIfNeeded()
            syncToggleHotkey()
            render()
        } else {
            unregisterToggleHotkey()
            stop()
            AgentSessionMonitor.shared.applySettings(underMaster: false)
            CalendarGlanceMonitor.shared.applySettings(underMaster: false)
            LocalAppUsageTracker.shared.shutdown()
        }
    }

    private func start() {
        if panel == nil { prepare() }
        NowPlayingMonitor.shared.onChange = { [weak self] in self?.nowPlayingChanged() }
        AgentSessionMonitor.shared.onChange = { [weak self] in self?.agentsChanged() }
        CrewManager.shared.onCapReached = { [weak self] id in self?.presentCrewNotice(crewID: id) }
        CrewManager.shared.startIfNeeded()          // P7b: the relay listens to windowless sessions; stale crew folders go
        AgentTalkSender.shared.onChange = { [weak self] in self?.agentRepliesChanged() }
        CalendarGlanceMonitor.shared.onChange = { [weak self] in self?.calendarChanged() }
        if monitors.isEmpty {
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown]
            if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
                let type = event.type
                runOnMainActor { self?.handle(type) }
            }) {
                monitors.append(global)
            }
            if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
                let type = event.type
                MainActor.assumeIsolated { self?.handle(type) }
                return event   // a local monitor must return the event or it swallows the input
            }) {
                monitors.append(local)
            }
            dragSession = NotchDragSession(currentChangeCount: NSPasteboard(name: .drag).changeCount)
        }
        installFullscreenObserversIfNeeded()
        restoreClockStateIfNeeded()
        render()   // a tray that already holds files shows its badge right away
    }

    private func installFullscreenObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                runOnMainActor { self?.refreshFullscreenVisibility() }
            })
        }
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            runOnMainActor {
                guard let self else { return }
                self.isSystemSleeping = true
                self.render()
            }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            runOnMainActor {
                guard let self else { return }
                self.isSystemSleeping = false
                self.handleSystemWake()
                self.render()
            }
        })
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            runOnMainActor { self?.refreshFullscreenVisibility() }
        }
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                runOnMainActor {
                    self?.persistClockState()
                    self?.closeMirror()
                    self?.websiteAnalyticsViewModel?.prepareForTermination()
                }
            }
        }
        if modalWindowObservers.isEmpty {
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.willCloseNotification,
                NSWindow.willBeginSheetNotification,
                NSWindow.didEndSheetNotification,
            ]
            modalWindowObservers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    runOnMainActor { self?.syncPanelLevelForModals() }
                }
            }
        }
    }

    private func refreshFullscreenVisibility() {
        fullscreenInspections.removeAll()
        render()
    }

    func stop() {
        NotchMessageModel.shared.handleTabDisabled()
        NotchFeedbackModel.shared.handleTabDisabled()
        NotchLocalChatModel.shared.handleTabDisabled()
        model.todos?.endTransientState()
        model.shortcuts?.onCloseOrTabSwitch()
        NotchCaptureHandoffCoordinator.shared.cancelInFlight()
        model.imageConvert?.handleSurfaceClosed()
        NotchSoundsEngine.shared.stopAll()
        persistClockState()
        if model.extraModule == .scratchpad { NotchScratchpadStore.shared.flush() }
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver); self.terminateObserver = nil }
        for obs in modalWindowObservers { NotificationCenter.default.removeObserver(obs) }
        modalWindowObservers.removeAll()
        fullscreenInspections.removeAll()
        cancelWork()
        if let m = clipboardKeyMonitor { NSEvent.removeMonitor(m); clipboardKeyMonitor = nil }
        if let m = galleryKeyMonitor { NSEvent.removeMonitor(m); galleryKeyMonitor = nil }
        if let m = hubKeyMonitor { NSEvent.removeMonitor(m); hubKeyMonitor = nil }
        if let m = swipeMonitor { NSEvent.removeMonitor(m); swipeMonitor = nil }
        isDragOutActive = false
        isDropTargeted = false
        isDropImporting = false
        activityWork?.cancel(); activityWork = nil
        activityQueue.clear()
        countdownTicker?.invalidate(); countdownTicker = nil
        hydrationWork?.cancel(); hydrationWork = nil
        clockSuite = NotchClockSuite()
        didRestoreClockState = false
        syncClockModel(at: Date())
        NowPlayingMonitor.shared.stop()
        nowPlayingTicker?.invalidate(); nowPlayingTicker = nil
        model.nowPlaying = nil; model.nowPlayingArtwork = nil; model.nowPlayingPosition = nil
        model.nowPlayingAvailability = .off
        samples.removeAll()
        machine.handle(.disabled, settings: settings, now: Date())
        syncEscapeShortcut()
        state = machine.state
        // P6 review: stop() bypasses dispatch(), so a reply being composed when the notch is switched off must be
        // ended here, or its Esc monitor stays installed and the stale draft comes back with the notch.
        model.agentReplyTarget = nil
        model.agentReplyText = ""
        model.newWindowlessOpen = false
        model.newWindowlessText = ""
        model.crewBoard = nil      // P7b review: like the other transient Agents-page states
        model.isPinned = false
        model.isEditingDashboard = false
        openedViaHotkey = false
        unregisterToggleHotkey()
        releaseToggleRecordMonitor()
        isRecordingToggleHotkey = false
        model.isSearchingWeatherCity = false
        weatherViewModel?.close()
        wasWeatherOpen = false
        model.isSearchingStock = false
        stocksViewModel?.close()
        wasStocksOpen = false
        revenueViewModel?.close()
        wasRevenueOpen = false
        websiteAnalyticsViewModel?.prepareForTermination()
        wasWebsiteAnalyticsOpen = false
        model.isCreatingReminder = false
        remindersViewModel?.close()
        wasRemindersOpen = false
        closeMirror()
        if wasTeleprompterOpen { NotchTeleprompterController.shared.handleIslandClosed() }
        NotchTeleprompterController.shared.closeReaderWindow()
        wasTeleprompterOpen = false
        model.isEditingUtility = false
        model.isEditingTeleprompter = false
        isSystemSleeping = false
        renderedDisplayID = nil
        syncAgentReplyKeyboard()
        hideDragSensor()
        dragSensorPanel = nil
        panel?.hide()
        panel = nil
        detailPanel?.orderOut(nil)
    }

    // MARK: Public intents

    /// Deliberate open: an explicit destination wins; otherwise active file work prioritizes `.files`;
    /// otherwise use the configured click rule. Respects the unified tab catalog and opens Settings recovery
    /// when every destination is hidden or unavailable.
    func reveal(page: NotchSurfaceMachine.Page? = nil) {
        reveal(destination: page.map(NotchDestinationID.init(page:)))
    }

    func reveal(destination: NotchDestinationID?) {
        if !state.isOpen {
            let pointer = NSEvent.mouseLocation
            let pointerScreen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? WindowManager.screenUnderPointer()
            surfaceScreen = resolveSurfaceScreen(pointerScreen: pointerScreen, busy: false) ?? pointerScreen
            let targetNotch = Self.notch(on: pointerScreen)
            // When summoned deliberately while the pointer is away from the notch (e.g. ⌘⇧V, Toggle Notch
            // hotkey, Command Palette, or URL scheme), hold the surface open until explicit dismiss / click-outside.
            if !NotchSurfaceLayout.mayHitCollapsedHover(point: pointer, screen: pointerScreen.frame, notch: targetNotch) {
                openedViaHotkey = true
                leftAt = nil; graceWork?.cancel(); graceWork = nil
            }
        }
        let avail = destinationAvailability
        model.destinationAvailability = avail
        let visibleAll = model.tabCatalog.visibleDestinations(availability: avail)

        guard !visibleAll.isEmpty else {
            dispatch(.openAllHiddenRecovery)
            if NSEvent.pressedMouseButtons == 0 {
                panel?.makeKeyAndOrderFront(nil)
            }
            return
        }

        if let explicit = destination {
            if let resolved = model.tabCatalog.fallbackDestination(from: explicit, availability: avail) {
                openResolvedDestination(resolved)
            } else {
                dispatch(.openAllHiddenRecovery)
            }
            if NSEvent.pressedMouseButtons == 0 {
                panel?.makeKeyAndOrderFront(nil)
            }
            return
        }

        let visibleLegacy = model.tabCatalog.visibleLegacyPages(availability: avail)
        let activeFileOp = model.task?.isRunning == true
            || model.task?.isAwaitingReview == true
            || FileOperationQueue.shared.hasActiveWork
        if activeFileOp, visibleLegacy.contains(.files) {
            DropTrayStore.shared.refreshStatuses()
            dispatch(.activateOn(.files))
        } else if !visibleLegacy.isEmpty {
            let activity = NotchHoverOpen.Activity(itemCount: machine.itemCount,
                                                  trackPlaying: NowPlayingMonitor.shared.hasTrack,
                                                  agentNeedsYou: model.agentsNeedingYou > 0,
                                                  lastPage: lastHubPage)
            let target = NotchExpandPriority.resolveOpenPage(
                explicitPage: nil,
                clickRule: NotchClickOpen.parse(clickOpensRaw),
                activity: activity,
                shown: visibleLegacy,
                hasActiveFileOperation: false
            )
            if target == .files {
                DropTrayStore.shared.refreshStatuses()
            }
            dispatch(.activateOn(target))
        } else if let firstExtra = visibleAll.first {
            openResolvedDestination(firstExtra)
        }
        if NSEvent.pressedMouseButtons == 0 {
            panel?.makeKeyAndOrderFront(nil)
        }
    }

    private func openResolvedDestination(_ id: NotchDestinationID) {
        if let page = id.legacyPage {
            if page == .files {
                DropTrayStore.shared.refreshStatuses()
            }
            dispatch(.activateOn(page))
        } else if let extra = id.extraModule {
            dispatch(.openExtra(extra))
        }
    }

    /// A tab in the open hub (B5). A hidden page resolves via the unified catalog (or recovery when all-hidden).
    func switchPage(_ page: NotchSurfaceMachine.Page) {
        let avail = destinationAvailability
        if let resolved = model.tabCatalog.fallbackDestination(from: NotchDestinationID(page: page), availability: avail) {
            if let p = resolved.legacyPage {
                dispatch(.switchPage(p))
            } else if let e = resolved.extraModule {
                dispatch(.openExtra(e))
            }
        } else {
            dispatch(.openAllHiddenRecovery)
        }
    }

    func togglePin() {
        model.isPinned.toggle()
        render()
    }

    func focusClipboardSearch() {
        guard case .expanded(.clipboard) = machine.state, model.extraModule == nil else { return }
        panel?.makeKeyAndOrderFront(nil)
        model.clipboard.focusSearchRequest += 1
    }

    func dismiss() {
        model.isPinned = false
        model.isEditingDashboard = false
        openedViaHotkey = false
        dispatch(.dismiss)
    }

    // MARK: - Global Toggle Notch Hotkey (Carbon, zero permissions)

    /// 'XFdi' — unique Carbon signature for XFinder Dynamic Island toggle hotkey.
    private static let toggleHotKeySignature: OSType = 0x58466469
    private static let toggleHotKeyID: UInt32 = 1

    /// Stored chord as `(keyCode, NSEvent.ModifierFlags.rawValue)` — default `⌥Space` (keyCode 49, Option).
    nonisolated static func storedToggleChordRaw() -> (keyCode: Int, nsModifiers: Int) {
        let d = UserDefaults.standard
        let code = d.object(forKey: "notch.toggleHotkeyCode") as? Int ?? 49 // Space
        let nsRaw = d.object(forKey: "notch.toggleHotkeyModifiers") as? Int
            ?? Int(NSEvent.ModifierFlags.option.rawValue)
        return (code, nsRaw)
    }

    nonisolated private static func storedToggleCarbonHotkey() -> (keyCode: UInt32, carbonModifiers: UInt32) {
        let (code, nsRaw) = storedToggleChordRaw()
        var carbon: UInt32 = 0
        if nsRaw & Int(NSEvent.ModifierFlags.command.rawValue) != 0 { carbon |= UInt32(cmdKey) }
        if nsRaw & Int(NSEvent.ModifierFlags.option.rawValue) != 0 { carbon |= UInt32(optionKey) }
        if nsRaw & Int(NSEvent.ModifierFlags.control.rawValue) != 0 { carbon |= UInt32(controlKey) }
        if nsRaw & Int(NSEvent.ModifierFlags.shift.rawValue) != 0 { carbon |= UInt32(shiftKey) }
        return (UInt32(code), carbon)
    }

    func syncToggleHotkey() {
        guard enabled, toggleHotkeyEnabled, !isRecordingToggleHotkey else {
            unregisterToggleHotkey()
            return
        }
        registerToggleHotkey()
    }

    private func registerToggleHotkey() {
        installToggleCarbonHandlerIfNeeded()
        unregisterToggleHotkey()
        let hk = Self.storedToggleCarbonHotkey()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            hk.keyCode, hk.carbonModifiers,
            EventHotKeyID(signature: Self.toggleHotKeySignature, id: Self.toggleHotKeyID),
            GetApplicationEventTarget(), 0, &ref
        )
        if status == noErr { toggleHotKeyRef = ref }
    }

    private func unregisterToggleHotkey() {
        if let ref = toggleHotKeyRef { UnregisterEventHotKey(ref) }
        toggleHotKeyRef = nil
    }

    private func installToggleCarbonHandlerIfNeeded() {
        guard toggleCarbonHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            GetEventParameter(event,
                              UInt32(kEventParamDirectObject),
                              UInt32(typeEventHotKeyID),
                              nil,
                              MemoryLayout<EventHotKeyID>.size,
                              nil,
                              &id)
            guard id.signature == NotchSurfaceController.toggleHotKeySignature,
                  id.id == NotchSurfaceController.toggleHotKeyID
            else { return OSStatus(eventNotHandledErr) }
            let c = Unmanaged<NotchSurfaceController>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in c.toggleNotchFromHotkey() }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec,
                            Unmanaged.passUnretained(self).toOpaque(), &toggleCarbonHandler)
    }

    func toggleNotchFromHotkey() {
        guard enabled else { return }
        if case .expanded = state {
            dismiss()
            return
        }
        let pid = captureClipboardTargetPIDOnOpen(existing: nil)
        model.clipboard.beginSession(lockOn: ClipboardShelfController.shared.touchIDLockEnabled, targetPID: pid)
        openedViaHotkey = true
        leftAt = nil; graceWork?.cancel(); graceWork = nil
        if model.tabCatalog.isEnabled(.home) {
            reveal(destination: .home)
        } else {
            reveal(destination: nil)
        }
    }

    // MARK: - Dynamic Notch Dashboard Cards, Edit Mode, Timer Detach, Profile & GitHub Persistence

    private static let customAIAppsKey = "notch.dashboardCustomAIApps.v1"
    private static let showAvatarKey = "notch.profile.showAvatarInNotch.v1"
    private var floatingTimerPanel: NSPanel?
    private var floatingTimerMoveObserver: NSObjectProtocol?

    func loadDashboardState() {
        let d = UserDefaults.standard
        model.dashboardLayout = NotchDashboardLayoutState.decode(d.data(forKey: NotchDashboardLayoutState.storageKey))
        model.dashboardProjects = NotchDashboardProject.decode(d.data(forKey: NotchDashboardProject.storageKey))
        model.dashboardFavoriteApps = NotchDashboardFavoriteApp.decode(d.data(forKey: NotchDashboardFavoriteApp.storageKey))
        model.dashboardCustomAIApps = NotchDashboardFavoriteApp.decode(d.data(forKey: Self.customAIAppsKey))
        model.timerTheme = NotchTimerTheme.parse(d.string(forKey: NotchTimerTheme.storageKey))
        model.musicCardAlignment = NotchMusicCardAlignment.parse(d.string(forKey: NotchMusicCardAlignment.storageKey))
        model.showPausedMediaInPill = d.object(forKey: NotchMusicCardAlignment.showPausedInPillKey) as? Bool ?? true
        model.showAvatarInNotch = d.object(forKey: Self.showAvatarKey) as? Bool ?? true
        model.profileAvatarImage = loadSavedProfileAvatar()
        let ghUser = (d.string(forKey: NotchGitHubRules.usernameStorageKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        model.githubUsername = ghUser
        if !ghUser.isEmpty {
            refreshGitHubActivity()
        }
    }

    /// Unconditionally opens one of the 5 BuildNotch top-level shell tabs (`Home`, `Dev Tools`, `File Tray`,
    /// `Clipboard`, `System`) or `AI Usage` / any Dashboard Card detail destination without being blocked by
    /// legacy `tabCatalog` hiding.
    func selectPrimaryShellTab(_ id: NotchDestinationID) {
        if id != .home && model.isEditingDashboard {
            model.isEditingDashboard = false
        }
        sectionsReturnDestination = nil
        openResolvedDestination(id)
    }

    func addDashboardCustomAIApp(path: String, name: String) {
        guard !path.isEmpty else { return }
        var list = model.dashboardCustomAIApps
        guard !list.contains(where: { $0.path == path }) else { return }
        list.insert(NotchDashboardFavoriteApp(name: name, path: path), at: 0)
        model.dashboardCustomAIApps = list
        UserDefaults.standard.set(NotchDashboardFavoriteApp.encode(list), forKey: Self.customAIAppsKey)
    }

    func removeDashboardCustomAIApp(path: String) {
        var list = model.dashboardCustomAIApps
        list.removeAll { $0.path == path }
        model.dashboardCustomAIApps = list
        UserDefaults.standard.set(NotchDashboardFavoriteApp.encode(list), forKey: Self.customAIAppsKey)
    }

    // MARK: - Timer Themes, Config & Detached Floating Timer Window (BuildNotch Spec §1.1.2 & §3.1.C)

    func setTimerTheme(_ theme: NotchTimerTheme) {
        model.timerTheme = theme
        UserDefaults.standard.set(theme.rawValue, forKey: NotchTimerTheme.storageKey)
    }

    func updatePomodoroConfig(
        focusMinutes: Int,
        shortBreakMinutes: Int,
        longBreakMinutes: Int,
        autoStartBreaks: Bool,
        autoStartNextFocus: Bool
    ) {
        let now = Date()
        let cfg = NotchPomodoro.Config(
            focusMinutes: focusMinutes,
            shortBreakMinutes: shortBreakMinutes,
            longBreakMinutes: longBreakMinutes,
            cyclesBeforeLongBreak: clockSuite.pomodoro.config.cyclesBeforeLongBreak,
            autoStartBreaks: autoStartBreaks,
            autoStartNextFocus: autoStartNextFocus
        )
        clockSuite.pomodoro = clockSuite.pomodoro.updating(config: cfg)
        commitClockChange(at: now, forceRender: true)
    }

    func detachFocusTimer() {
        guard !model.isTimerDetached else { return }
        model.isTimerDetached = true
        let screen = surfaceScreen ?? NSScreen.main ?? NSScreen.screens.first
        let size = CGSize(width: 196, height: 210)
        let origin: CGPoint = {
            guard let f = screen?.visibleFrame else { return CGPoint(x: 420, y: 420) }
            return CGPoint(x: f.midX + 180, y: f.maxY - size.height - 96)
        }()

        let floatPanel = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        floatPanel.isOpaque = false
        floatPanel.backgroundColor = .clear
        floatPanel.hasShadow = true
        floatPanel.level = .floating
        floatPanel.isMovableByWindowBackground = true
        floatPanel.hidesOnDeactivate = false
        floatPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = DetachedFocusTimerHost(model: model) { [weak self] in
            self?.redockFocusTimer()
        }
        floatPanel.contentView = NSHostingView(rootView: root)
        floatPanel.orderFrontRegardless()
        floatingTimerPanel = floatPanel

        floatingTimerMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: floatPanel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkFloatingTimerRedockProximity()
            }
        }

        // Collapse Notch to Pill (amber countdown shows automatically while Timer runs)
        dismiss()
        syncClockModel(at: Date())
        render()
    }

    func redockFocusTimer() {
        if let obs = floatingTimerMoveObserver {
            NotificationCenter.default.removeObserver(obs)
            floatingTimerMoveObserver = nil
        }
        floatingTimerPanel?.orderOut(nil)
        floatingTimerPanel = nil
        guard model.isTimerDetached else { return }
        model.isTimerDetached = false
        syncClockModel(at: Date())
        render()
    }

    private func checkFloatingTimerRedockProximity() {
        guard let floating = floatingTimerPanel,
              let notchPanel = panel,
              notchPanel.isVisible,
              case .expanded = machine.state else { return }
        // If user drags the floating Timer widget back inside the open Notch area, re-dock immediately.
        let center = CGPoint(x: floating.frame.midX, y: floating.frame.midY)
        if notchPanel.frame.insetBy(dx: 12, dy: 12).contains(center), NSEvent.pressedMouseButtons == 0 {
            redockFocusTimer()
        }
    }

    // MARK: - Music Settings (BuildNotch Spec §4.6)

    func setMusicCardAlignment(_ alignment: NotchMusicCardAlignment) {
        model.musicCardAlignment = alignment
        UserDefaults.standard.set(alignment.rawValue, forKey: NotchMusicCardAlignment.storageKey)
    }

    func setShowPausedMediaInPill(_ show: Bool) {
        model.showPausedMediaInPill = show
        UserDefaults.standard.set(show, forKey: NotchMusicCardAlignment.showPausedInPillKey)
        render()
    }

    // MARK: - Profile Avatar Settings (BuildNotch Spec §4.3)

    private func profileAvatarURL() -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/XFinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("profile-avatar.png")
    }

    private func loadSavedProfileAvatar() -> NSImage? {
        let url = profileAvatarURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return NSImage(contentsOf: url)
    }

    func pickProfileAvatarViaPanel() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.image]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        let wasPinned = model.isPinned
        model.isPinned = true
        let response = picker.runModal()
        model.isPinned = wasPinned
        guard response == .OK, let src = picker.url, let img = NSImage(contentsOf: src),
              let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        let dest = profileAvatarURL()
        try? png.write(to: dest, options: .atomic)
        model.profileAvatarImage = NSImage(data: png)
    }

    func clearProfileAvatar() {
        try? FileManager.default.removeItem(at: profileAvatarURL())
        model.profileAvatarImage = nil
    }

    func setShowAvatarInNotch(_ show: Bool) {
        model.showAvatarInNotch = show
        UserDefaults.standard.set(show, forKey: Self.showAvatarKey)
    }

    // MARK: - GitHub Activity Connector & Keychain Storage (BuildNotch Spec §3.1.G & §4.4)

    var hasGitHubToken: Bool {
        Self.readGitHubTokenFromKeychain() != nil
    }

    func connectGitHub(username: String, token: String?) {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
        model.githubUsername = cleanUser
        UserDefaults.standard.set(cleanUser, forKey: NotchGitHubRules.usernameStorageKey)
        if let token {
            let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedToken.isEmpty {
                Self.saveGitHubTokenToKeychain(trimmedToken)
            }
        }
        guard !cleanUser.isEmpty else {
            model.githubSnapshot = nil
            model.githubAvatarImage = nil
            model.githubStatusMessage = nil
            return
        }
        refreshGitHubActivity()
    }

    func disconnectGitHub() {
        model.githubUsername = ""
        model.githubSnapshot = nil
        model.githubAvatarImage = nil
        model.githubStatusMessage = nil
        UserDefaults.standard.removeObject(forKey: NotchGitHubRules.usernameStorageKey)
        Self.deleteGitHubTokenFromKeychain()
    }

    func refreshGitHubActivity() {
        let username = model.githubUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else { return }
        let token = Self.readGitHubTokenFromKeychain()
        model.githubLoading = true
        model.githubStatusMessage = L10n.t("Đang đọc GitHub…")

        Task.detached(priority: .utility) {
            let snap = await Self.fetchGitHubHeatmap(username: username, token: token)
            var avatarImg: NSImage? = nil
            if let urlStr = snap?.avatarURL, let url = URL(string: urlStr),
               let (data, resp) = try? await URLSession.shared.data(from: url),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                avatarImg = NSImage(data: data)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.model.githubLoading = false
                if let snap {
                    self.model.githubSnapshot = snap
                    if let avatarImg { self.model.githubAvatarImage = avatarImg }
                    self.model.githubStatusMessage = "\(L10n.t("Đã liên kết "))@\(snap.username)"
                } else {
                    self.model.githubStatusMessage = L10n.t("Không tải được dữ liệu GitHub — kiểm tra tên người dùng hoặc mạng.")
                }
            }
        }
    }

    private nonisolated static func fetchGitHubHeatmap(username: String, token: String?) async -> NotchGitHubRules.Snapshot? {
        let now = Date()
        if let token, !token.isEmpty, let url = URL(string: "https://api.github.com/graphql") {
            let query = """
            query($login: String!) {
              user(login: $login) {
                avatarUrl(size: 96)
                contributionsCollection {
                  contributionCalendar {
                    totalContributions
                    weeks {
                      contributionDays {
                        date
                        contributionCount
                        contributionLevel
                      }
                    }
                  }
                }
              }
            }
            """
            let payload: [String: Any] = ["query": query, "variables": ["login": username]]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 8
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("XFinder", forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let parsed = NotchGitHubRules.parseGraphQLContributions(data, username: username, now: now) {
                return parsed
            }
        }

        guard let encoded = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://github.com/users/\(encoded)/contributions") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("XFinder", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }
        return NotchGitHubRules.parseContributionsHTML(html, username: username, now: now)
    }

    private nonisolated static func readGitHubTokenFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.xfinder.app.github",
            kSecAttrAccount as String: "pat",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8), !str.isEmpty else { return nil }
        return str
    }

    private nonisolated static func saveGitHubTokenToKeychain(_ token: String) {
        guard let data = token.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.xfinder.app.github",
            kSecAttrAccount as String: "pat",
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            var insert = query
            insert.merge(attrs) { _, new in new }
            SecItemAdd(insert as CFDictionary, nil)
        }
    }

    private nonisolated static func deleteGitHubTokenFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.xfinder.app.github",
            kSecAttrAccount as String: "pat",
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func saveDashboardLayout(_ state: NotchDashboardLayoutState) {
        let clean = state.normalized()
        model.dashboardLayout = clean
        UserDefaults.standard.set(NotchDashboardLayoutState.encode(clean), forKey: NotchDashboardLayoutState.storageKey)
    }

    func toggleDashboardEditMode() {
        model.isEditingDashboard.toggle()
        if model.isEditingDashboard {
            leftAt = nil; graceWork?.cancel(); graceWork = nil
        }
    }

    func toggleDashboardCard(_ id: NotchDashboardCardID) {
        saveDashboardLayout(model.dashboardLayout.toggling(id))
    }

    func moveDashboardCard(_ source: NotchDashboardCardID, to target: NotchDashboardCardID) {
        let updated = model.dashboardLayout.moving(source, to: target)
        guard updated != model.dashboardLayout else { return }
        saveDashboardLayout(updated)
    }

    func moveDashboardCardVisible(_ id: NotchDashboardCardID, by delta: Int) {
        let updated = model.dashboardLayout.movingVisible(id, by: delta)
        guard updated != model.dashboardLayout else { return }
        saveDashboardLayout(updated)
    }

    func applyDashboardPreset(_ preset: NotchDashboardPreset) {
        saveDashboardLayout(model.dashboardLayout.applyingPreset(preset))
    }

    func resetDashboardLayout() {
        saveDashboardLayout(.defaultState)
    }

    func nextDashboardQuote() {
        model.dashboardQuoteIndex = NotchDashboardQuotes.nextIndex(after: model.dashboardQuoteIndex)
    }

    func addDashboardProjectViaPanel() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = L10n.t("Thêm")
        let wasPinned = model.isPinned
        model.isPinned = true
        let response = picker.runModal()
        model.isPinned = wasPinned
        guard response == .OK, let url = picker.url else { return }
        let path = url.path
        var list = model.dashboardProjects
        guard !list.contains(where: { $0.path == path }) else { return }
        list.append(NotchDashboardProject(name: url.lastPathComponent, path: path))
        model.dashboardProjects = list
        UserDefaults.standard.set(NotchDashboardProject.encode(list), forKey: NotchDashboardProject.storageKey)
    }

    func removeDashboardProject(_ id: UUID) {
        var list = model.dashboardProjects
        list.removeAll { $0.id == id }
        model.dashboardProjects = list
        UserDefaults.standard.set(NotchDashboardProject.encode(list), forKey: NotchDashboardProject.storageKey)
    }

    func openDashboardProject(_ project: NotchDashboardProject) {
        dismiss()
        NSWorkspace.shared.open(URL(fileURLWithPath: project.path))
    }

    func addDashboardFavoriteApp(path: String, name: String) {
        guard !path.isEmpty else { return }
        var list = model.dashboardFavoriteApps
        guard !list.contains(where: { $0.path == path }) else { return }
        list.append(NotchDashboardFavoriteApp(name: name, path: path))
        model.dashboardFavoriteApps = list
        UserDefaults.standard.set(NotchDashboardFavoriteApp.encode(list), forKey: NotchDashboardFavoriteApp.storageKey)
    }

    func removeDashboardFavoriteApp(path: String) {
        var list = model.dashboardFavoriteApps
        list.removeAll { $0.path == path }
        model.dashboardFavoriteApps = list
        UserDefaults.standard.set(NotchDashboardFavoriteApp.encode(list), forKey: NotchDashboardFavoriteApp.storageKey)
    }

    func selectPomodoroPhase(_ phase: NotchPomodoro.Phase) {
        let now = Date()
        clockSuite.selectedMode = .pomodoro
        clockSuite.pomodoro = clockSuite.pomodoro.selecting(phase: phase)
        commitClockChange(at: now, forceRender: true)
    }

    func beginRecordingToggleHotkey() {
        guard !isRecordingToggleHotkey else { return }
        isRecordingToggleHotkey = true
        unregisterToggleHotkey()
        toggleRecordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Esc — cancel
                Task { @MainActor in self.cancelRecordingToggleHotkey() }
                return nil
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard !mods.intersection([.command, .option, .control]).isEmpty else { return event }
            let code = Int(event.keyCode)
            let modsRaw = Int(mods.rawValue)
            let chars = event.charactersIgnoringModifiers ?? ""
            Task { @MainActor in
                self.finishRecordingToggleHotkey(keyCode: code, modifiersRaw: modsRaw, characters: chars)
            }
            return nil
        }
    }

    func cancelRecordingToggleHotkey() {
        releaseToggleRecordMonitor()
        isRecordingToggleHotkey = false
        syncToggleHotkey()
    }

    private func finishRecordingToggleHotkey(keyCode: Int, modifiersRaw: Int, characters: String) {
        let d = UserDefaults.standard
        d.set(keyCode, forKey: "notch.toggleHotkeyCode")
        d.set(modifiersRaw, forKey: "notch.toggleHotkeyModifiers")
        let label = Self.formatHotkeyLabel(keyCode: keyCode, modifiersRaw: modifiersRaw, characters: characters)
        d.set(label, forKey: "notch.toggleHotkeyLabel")
        toggleHotkeyLabel = label
        releaseToggleRecordMonitor()
        isRecordingToggleHotkey = false
        syncToggleHotkey()
    }

    private func releaseToggleRecordMonitor() {
        if let m = toggleRecordMonitor { NSEvent.removeMonitor(m) }
        toggleRecordMonitor = nil
    }

    nonisolated private static func formatHotkeyLabel(keyCode: Int, modifiersRaw: Int, characters: String) -> String {
        var s = ""
        if modifiersRaw & Int(NSEvent.ModifierFlags.control.rawValue) != 0 { s += "⌃" }
        if modifiersRaw & Int(NSEvent.ModifierFlags.option.rawValue) != 0 { s += "⌥" }
        if modifiersRaw & Int(NSEvent.ModifierFlags.shift.rawValue) != 0 { s += "⇧" }
        if modifiersRaw & Int(NSEvent.ModifierFlags.command.rawValue) != 0 { s += "⌘" }
        if keyCode == 49 { return s + "Space" }
        let named = ShortcutCatalog.Chord.keyName(for: UInt16(clamping: keyCode))
        if !named.hasPrefix("Key ") { return s + named }
        let upper = characters.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return s + (upper.isEmpty ? "#\(keyCode)" : upper)
    }

    func setUtilityEditing(_ editing: Bool) {
        model.isEditingUtility = editing
        if editing { ensurePanelKeyForKeyboard() }
    }

    func hideForCapture(then completion: @escaping @MainActor () -> Void) {
        dismiss()
        panel?.hide()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            completion()
        }
    }

    // MARK: - Section Gallery, Extra Modules & Phase 2 Weather Registration

    private var galleryKeyMonitor: Any?
    private var weatherCoordinator: WeatherCoordinator?
    private(set) var weatherViewModel: WeatherViewModel?
    private var wasWeatherOpen = false
    var isWeatherAvailable: Bool { weatherViewModel != nil }

    private var stocksCoordinator: StocksCoordinator?
    private(set) var stocksViewModel: StocksViewModel?
    private var wasStocksOpen = false
    var isStocksAvailable: Bool { stocksViewModel != nil }

    private var revenueCoordinator: RevenueCoordinator?
    private(set) var revenueViewModel: RevenueViewModel?
    private var isLiveRevenueAttached = false
    private var wasRevenueOpen = false
    var isRevenueAvailable: Bool { revenueViewModel != nil }
    private(set) var websiteAnalyticsViewModel: WebsiteAnalyticsViewModel?
    private var wasWebsiteAnalyticsOpen = false

    /// Explicitly registers or removes a WeatherProvider.
    /// Production starts unconfigured (`nil`), registering neither fixture nor Open-Meteo Free API by default,
    /// and making zero network requests at launch.
    func configureWeather(
        provider: WeatherProvider?,
        cache: WeatherCacheStore = WeatherCacheStore(),
        locationStore: WeatherLocationStore? = UserDefaultsWeatherLocationStore(),
        locationService: WeatherLocationService = DefaultWeatherLocationService(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        weatherViewModel?.close()
        wasWeatherOpen = false
        model.isSearchingWeatherCity = false

        guard let provider else {
            weatherCoordinator = nil
            weatherViewModel = nil
            model.weatherViewModel = nil
            model.weatherAvailable = false
            model.destinationAvailability = destinationAvailability
            refreshPinnedTools()
            reconcileActiveDestinationIfNeeded()
            render()
            syncWeatherLifecycle()
            return
        }

        let coordinator = WeatherCoordinator(
            provider: provider,
            cache: cache,
            locationStore: locationStore,
            locationService: locationService,
            clock: clock
        )
        let vm = WeatherViewModel(coordinator: coordinator)
        vm.onSearchVisibilityChanged = { [weak self] open in
            guard let self else { return }
            self.model.isSearchingWeatherCity = open
            if open {
                self.ensurePanelKeyForKeyboard()
            }
        }
        weatherCoordinator = coordinator
        weatherViewModel = vm
        model.weatherViewModel = vm
        model.weatherAvailable = true
        model.destinationAvailability = destinationAvailability
        render()
        syncWeatherLifecycle()
    }

    func reloadStocksProvider() {
        UserDefaults.standard.set(StocksAPIKey.Source.massive.rawValue,
                                  forKey: StocksAPIKey.Source.preferenceKey)
        let provider: StocksProvider = StocksAPIKey.read(for: .massive)
            .map { MassiveStocksProvider(apiKey: $0) } ?? YahooFinanceStocksProvider()
        configureStocks(provider: provider)
    }

    /// Registers a source without requesting quotes until Stocks is opened.
    func configureStocks(
        provider: StocksProvider?,
        watchlistStore: StocksWatchlistStore = UserDefaultsStocksWatchlistStore(),
        cache: StocksCacheStore = StocksCacheStore(),
        isConfigured: Bool = true,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        stocksViewModel?.close()
        wasStocksOpen = false
        model.isSearchingStock = false

        guard let provider else {
            stocksCoordinator = nil
            stocksViewModel = nil
            model.stocksViewModel = nil
            model.stocksAvailable = false
            model.destinationAvailability = destinationAvailability
            refreshPinnedTools()
            reconcileActiveDestinationIfNeeded()
            render()
            syncExtraModulesLifecycle()
            return
        }

        let coordinator = StocksCoordinator(
            provider: provider,
            watchlistStore: watchlistStore,
            cache: cache,
            isConfigured: isConfigured,
            clock: clock
        )
        let vm = StocksViewModel(coordinator: coordinator, clock: clock)
        vm.onSearchVisibilityChanged = { [weak self] open in
            guard let self else { return }
            self.model.isSearchingStock = open
            if open { self.ensurePanelKeyForKeyboard() }
        }
        vm.onOpenSettingsRequested = { [weak self] in
            self?.openInlineNotchSettings(showStocks: true)
        }
        stocksCoordinator = coordinator
        stocksViewModel = vm
        model.stocksViewModel = vm
        model.stocksAvailable = true
        model.destinationAvailability = destinationAvailability
        render()
        syncExtraModulesLifecycle()
    }

    /// Propagates watchlist edits made in Settings into the active Dynamic Island Stocks coordinator/view model.
    func reloadStocksWatchlist() {
        guard let coordinator = stocksCoordinator else { return }
        Task { [weak self] in
            await coordinator.reloadWatchlistFromStore()
            await MainActor.run {
                guard let self else { return }
                Task { await self.stocksViewModel?.syncState() }
            }
        }
    }

    /// Explicitly registers or removes a RevenueProvider (lazy nil by default in production).
    func configureRevenue(
        provider: RevenueProvider?,
        accountStore: RevenueAccountStore = InMemoryRevenueAccountStore(),
        cache: RevenueCacheStore = RevenueCacheStore(),
        credentialStore: RevenueCredentialStore? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        revenueViewModel?.close()
        wasRevenueOpen = false

        guard let provider else {
            revenueCoordinator = nil
            revenueViewModel = nil
            isLiveRevenueAttached = false
            model.revenueViewModel = nil
            model.revenueAvailable = false
            model.destinationAvailability = destinationAvailability
            refreshPinnedTools()
            reconcileActiveDestinationIfNeeded()
            render()
            syncExtraModulesLifecycle()
            return
        }

        let coordinator = RevenueCoordinator(
            provider: provider,
            accountStore: accountStore,
            cache: cache,
            credentialStore: credentialStore,
            clock: clock
        )
        let vm = RevenueViewModel(coordinator: coordinator, clock: clock)
        vm.onOpenSettingsRequested = { [weak self] in
            self?.openUnifiedSettings(destination: .revenue)
        }
        revenueCoordinator = coordinator
        revenueViewModel = vm
        isLiveRevenueAttached = (provider is LiveRevenueProvider)
        model.revenueViewModel = vm
        model.revenueAvailable = true
        model.destinationAvailability = destinationAvailability
        render()
        syncExtraModulesLifecycle()
    }

    /// Reconciles live Revenue adapter registration from saved non-secret account configs + account-scoped Keychain.
    /// Starts disconnected (no network calls) when no account has both a saved config and a stored Keychain token.
    func syncRevenueFromSavedAccounts(
        accountStore: RevenueAccountStore = UserDefaultsRevenueAccountStore(),
        credentialStore: RevenueCredentialStore = RevenueKeychainStore.shared
    ) {
        let saved = accountStore.loadConfigs()
        let active = saved.filter { _, cfg in
            credentialStore.hasToken(for: cfg.source, accountId: cfg.accountId)
        }
        if active.isEmpty {
            if isLiveRevenueAttached {
                configureRevenue(provider: nil)
            }
            return
        }
        if !isLiveRevenueAttached || revenueCoordinator == nil {
            let liveProvider = LiveRevenueProvider(credentialStore: credentialStore)
            configureRevenue(
                provider: liveProvider,
                accountStore: accountStore,
                credentialStore: credentialStore
            )
        }
    }

    /// Explicit Settings action: saves account-scoped token to Keychain + metadata to UserDefaults and activates live adapter.
    func connectRevenueAccount(
        _ config: SourceAccountConfig,
        token: String,
        accountStore: RevenueAccountStore = UserDefaultsRevenueAccountStore(),
        credentialStore: RevenueCredentialStore = RevenueKeychainStore.shared
    ) -> Bool {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingConfigs = accountStore.loadConfigs()
        let previousAccountId = existingConfigs[config.source]?.accountId

        if !trimmedToken.isEmpty {
            guard credentialStore.setToken(trimmedToken, for: config.source, accountId: config.accountId) else {
                return false
            }
        } else if !credentialStore.hasToken(for: config.source, accountId: config.accountId) {
            return false
        }

        if let previousAccountId, previousAccountId != config.accountId {
            credentialStore.deleteToken(for: config.source, accountId: previousAccountId)
        }
        accountStore.saveConfig(config)

        if isLiveRevenueAttached, let coord = revenueCoordinator {
            Task { await coord.configureSource(config) }
        } else {
            syncRevenueFromSavedAccounts(accountStore: accountStore, credentialStore: credentialStore)
        }
        return true
    }

    /// Explicit Settings action: cancels in-flight sync, deletes account-scoped Keychain token, clears cache and config.
    func disconnectRevenueAccount(
        _ source: RevenueSourceKind,
        accountStore: RevenueAccountStore = UserDefaultsRevenueAccountStore(),
        credentialStore: RevenueCredentialStore = RevenueKeychainStore.shared
    ) {
        let existing = accountStore.loadConfigs()
        if let prevId = existing[source]?.accountId {
            credentialStore.deleteToken(for: source, accountId: prevId)
        }
        accountStore.removeConfig(for: source)
        let remaining = accountStore.loadConfigs().filter { _, cfg in
            credentialStore.hasToken(for: cfg.source, accountId: cfg.accountId)
        }
        if let coord = revenueCoordinator, isLiveRevenueAttached {
            Task {
                await coord.disconnectSource(source)
                await MainActor.run {
                    if remaining.isEmpty {
                        self.configureRevenue(provider: nil)
                    }
                }
            }
        } else if remaining.isEmpty && isLiveRevenueAttached {
            configureRevenue(provider: nil)
        }
    }

    private func syncWeatherLifecycle() {
        syncExtraModulesLifecycle()
    }

    private func syncExtraModulesLifecycle() {
        let isExpanded: Bool = {
            if case .expanded = machine.state { return true }
            return false
        }()

        let weatherOpen = isExpanded && isWeatherAvailable && model.extraModule == .weather
        if weatherOpen && !wasWeatherOpen {
            wasWeatherOpen = true
            weatherViewModel?.onAppear()
        } else if !weatherOpen && wasWeatherOpen {
            wasWeatherOpen = false
            model.isSearchingWeatherCity = false
            weatherViewModel?.close()
        }

        let stocksOpen = isExpanded && isStocksAvailable && model.extraModule == .stocks
        if stocksOpen && !wasStocksOpen {
            wasStocksOpen = true
            stocksViewModel?.onAppear()
        } else if !stocksOpen && wasStocksOpen {
            wasStocksOpen = false
            model.isSearchingStock = false
            stocksViewModel?.close()
        }

        let revenueOpen = isExpanded && isRevenueAvailable && model.extraModule == .revenue
        if revenueOpen && !wasRevenueOpen {
            wasRevenueOpen = true
            revenueViewModel?.onAppear()
        } else if !revenueOpen && wasRevenueOpen {
            wasRevenueOpen = false
            revenueViewModel?.close()
        }

        let analyticsOpen = isExpanded && model.extraModule == .websiteAnalytics
        if analyticsOpen && !wasWebsiteAnalyticsOpen {
            wasWebsiteAnalyticsOpen = true
            ensureWebsiteAnalyticsViewModel().onAppear()
        } else if !analyticsOpen && wasWebsiteAnalyticsOpen {
            wasWebsiteAnalyticsOpen = false
            websiteAnalyticsViewModel?.close()
        }

        let teleprompterOpen = isExpanded && model.extraModule == .teleprompter
        if teleprompterOpen && !wasTeleprompterOpen {
            NotchTeleprompterController.shared.onEditingStateChanged = { [weak self] editing in
                guard let self else { return }
                self.model.isEditingTeleprompter = editing
                if editing { self.ensurePanelKeyForKeyboard() }
            }
        } else if !teleprompterOpen && wasTeleprompterOpen {
            NotchTeleprompterController.shared.handleIslandClosed()
        }
        wasTeleprompterOpen = teleprompterOpen

        let remindersOpen = isExpanded && model.extraModule == .reminders
        if remindersOpen && !wasRemindersOpen {
            wasRemindersOpen = true
            ensureRemindersViewModel().onAppear()
        } else if !remindersOpen && wasRemindersOpen {
            wasRemindersOpen = false
            model.isCreatingReminder = false
            remindersViewModel?.close()
        }
    }

    private var remindersViewModel: RemindersViewModel?
    private var wasRemindersOpen = false
    private var wasTeleprompterOpen = false

    @discardableResult
    func ensureWebsiteAnalyticsViewModel() -> WebsiteAnalyticsViewModel {
        if let existing = websiteAnalyticsViewModel {
            model.websiteAnalyticsViewModel = existing
            return existing
        }
        let viewModel = WebsiteAnalyticsViewModel.makeDefault()
        viewModel.onOpenSettingsRequested = { [weak self] in
            self?.openUnifiedSettings(destination: .websiteAnalytics)
        }
        websiteAnalyticsViewModel = viewModel
        model.websiteAnalyticsViewModel = viewModel
        viewModel.setDestinationEnabled(model.tabCatalog.isEnabled(.websiteAnalytics))
        return viewModel
    }

    @discardableResult
    private func ensureRemindersViewModel() -> RemindersViewModel {
        if let existing = remindersViewModel {
            model.remindersViewModel = existing
            return existing
        }
        let vm = RemindersViewModel(store: RemindersEventKitStore())
        vm.onComposerStateChanged = { [weak self] open in
            guard let self else { return }
            self.model.isCreatingReminder = open
            if open { self.ensurePanelKeyForKeyboard() }
        }
        remindersViewModel = vm
        model.remindersViewModel = vm
        return vm
    }

    @discardableResult
    private func ensureEmojiModel() -> NotchEmojiModel {
        if let existing = model.emoji { return existing }
        let created = NotchEmojiModel()
        model.emoji = created
        return created
    }

    @discardableResult
    private func ensureLinksModel() -> NotchLinksModel {
        if let existing = model.links { return existing }
        let created = NotchLinksModel()
        model.links = created
        return created
    }

    @discardableResult
    private func ensureImageConvertModel() -> NotchImageConvertModel {
        if let existing = model.imageConvert { return existing }
        let created = NotchImageConvertModel()
        model.imageConvert = created
        return created
    }

    @discardableResult
    private func ensureTodosModel() -> NotchTodosModel {
        if let existing = model.todos { return existing }
        let created = NotchTodosModel()
        created.onRequestPanelKey = { [weak self] in self?.ensurePanelKeyForKeyboard() }
        model.todos = created
        return created
    }

    @discardableResult
    private func ensureShortcutsStore() -> AppleShortcutsStore {
        if let existing = model.shortcuts { return existing }
        let created = AppleShortcutsStore(runner: AppleShortcutsProcessRunner())
        model.shortcuts = created
        return created
    }

    /// Drops on-demand models for tabs explicitly disabled in Settings so disabled extensions hold zero RAM.
    private func releaseDisabledTabModels(catalog: NotchTabCatalogState) {
        if !catalog.isEnabled(.emoji) { model.emoji = nil }
        if !catalog.isEnabled(.links) { model.links = nil }
        if !catalog.isEnabled(.todos) {
            model.todos?.endTransientState()
            model.todos = nil
        }
        if !catalog.isEnabled(.shortcuts) {
            model.shortcuts?.onCloseOrTabSwitch()
            model.shortcuts = nil
        }
        if !catalog.isEnabled(.imageConvert),
           model.imageConvert?.state.isRunning != true,
           model.imageConvert?.isPickingFiles != true {
            model.imageConvert?.handleSurfaceClosed()
            model.imageConvert = nil
        }
        if !catalog.isEnabled(.reminders), !wasRemindersOpen {
            remindersViewModel?.close()
            remindersViewModel = nil
            model.remindersViewModel = nil
        }
        if !catalog.isEnabled(.websiteAnalytics), !wasWebsiteAnalyticsOpen {
            websiteAnalyticsViewModel?.close()
            websiteAnalyticsViewModel = nil
            model.websiteAnalyticsViewModel = nil
        }
    }

    /// Trims idle on-demand extension models under macOS memory pressure without touching active or running tabs.
    func relieveInactiveModules(_ plan: PressureRules.Plan) {
        let activeExtra = machine.state.isOpen ? machine.activeExtra : nil
        if activeExtra != .emoji { model.emoji = nil }
        if activeExtra != .links { model.links = nil }
        if activeExtra != .shortcuts {
            model.shortcuts?.onCloseOrTabSwitch()
            model.shortcuts = nil
        }
        if activeExtra != .todos, model.todos?.isComposing != true {
            model.todos?.endTransientState()
            model.todos = nil
        }
        if activeExtra != .imageConvert,
           model.imageConvert?.state.isRunning != true,
           model.imageConvert?.isPickingFiles != true {
            model.imageConvert?.handleSurfaceClosed()
            model.imageConvert = nil
        }
        if activeExtra != .reminders, !wasRemindersOpen {
            remindersViewModel?.close()
            remindersViewModel = nil
            model.remindersViewModel = nil
        }
        if activeExtra != .websiteAnalytics, !wasWebsiteAnalyticsOpen {
            websiteAnalyticsViewModel?.close()
            websiteAnalyticsViewModel = nil
            model.websiteAnalyticsViewModel = nil
        }
    }

    func toggleSectionsGallery() {
        if machine.activeExtra == .sections {
            returnFromSectionsGallery()
        } else {
            openSectionsGallery()
        }
    }

    private func openSectionsGallery() {
        if machine.activeExtra != .sections {
            sectionsReturnDestination = machine.showingAllHiddenRecovery ? nil : activeDestinationID()
        }
        dispatch(.openExtra(.sections))
        ensurePanelKeyForKeyboard()
    }

    func returnFromSectionsGallery() {
        guard machine.activeExtra == .sections else { return }
        let available = destinationAvailability
        let previous = sectionsReturnDestination
        sectionsReturnDestination = nil
        let destination = previous.flatMap {
            model.tabCatalog.fallbackDestination(from: $0, availability: available)
        } ?? model.tabCatalog.visibleDestinations(availability: available).first
        if let destination {
            openResolvedDestination(destination)
        } else {
            dispatch(.openAllHiddenRecovery)
        }
    }

    func openExtraModule(_ extra: NotchExtraModule) {
        if extra == .sections {
            openSectionsGallery()
            return
        }
        guard let id = NotchDestinationID(extra: extra),
              model.tabCatalog.isOpenable(id, availability: destinationAvailability) else { return }
        dispatch(.openExtra(extra))
    }

    func closeExtraModule() {
        if machine.activeExtra == .settings { returnFromInlineNotchSettings(); return }
        if machine.activeExtra == .sections { returnFromSectionsGallery(); return }
        guard machine.activeExtra != nil else { return }
        dispatch(.closeExtra)
        reconcileActiveDestinationIfNeeded()
    }

    func selectGalleryDestination(_ dest: NotchGalleryDestination) {
        guard let id = NotchDestinationID(destination: dest) else { return }
        selectDestination(id)
    }

    func selectDestination(_ id: NotchDestinationID) {
        guard model.tabCatalog.isOpenable(id, availability: destinationAvailability) else { return }
        sectionsReturnDestination = nil
        openResolvedDestination(id)
    }

    private func syncGalleryKeyboard() {
        let wantsKeys = model.extraModule == .sections && machine.state.isOpen
        if wantsKeys {
            panel?.makeKeyAndOrderFront(nil)
            guard galleryKeyMonitor == nil else { return }
            galleryKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.panel?.isKeyWindow == true,
                      self.model.extraModule == .sections, self.machine.state.isOpen else { return e }
                if e.keyCode == 53 { // Esc
                    self.closeExtraModule()
                    return nil
                }
                return e
            }
        } else if let m = galleryKeyMonitor {
            NSEvent.removeMonitor(m)
            galleryKeyMonitor = nil
        }
    }

    /// The view calls this after files were dropped on the surface.
    func filesDropped() {
        isDropImporting = false
        dispatch(.dropped(count: DropTrayStore.shared.items.count))
    }

    func setDropTargeted(_ targeted: Bool) {
        guard isDropTargeted != targeted else { return }
        isDropTargeted = targeted
        if targeted {
            leftAt = nil; graceWork?.cancel(); graceWork = nil
        } else {
            tick()
        }
    }

    func beginDropImport() {
        isDropImporting = true
        leftAt = nil; graceWork?.cancel(); graceWork = nil
    }

    func endDropImport() {
        isDropImporting = false
    }

    func beginDragOutSession() {
        isDragOutActive = true
        leftAt = nil; graceWork?.cancel(); graceWork = nil
    }

    func endDragOutSession() {
        isDragOutActive = false
        leftAt = nil; graceWork?.cancel(); graceWork = nil
        tick()
    }

    func ensurePanelKeyForKeyboard() {
        guard machine.state.isOpen, NSEvent.pressedMouseButtons == 0 else { return }
        panel?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Drop Tray actions (XF-T41: Quick Look, Share, Browser Pane Queue)

    func quickLookTrayItems(_ items: [DropTrayStore.Item]) {
        DropTrayStore.shared.refreshStatuses()
        let liveIDs = Set(items.map(\.id))
        let urls = DropTrayStore.shared.items
            .filter { liveIDs.contains($0.id) && $0.status.isActionable }
            .map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else {
            model.notice = "Không thể xem nhanh — tệp đã di chuyển hoặc thiếu quyền."
            return
        }
        model.notice = nil
        quickLook.present(urls: urls)
    }

    func shareTrayItems(_ items: [DropTrayStore.Item], from anchorView: NSView? = nil) {
        DropTrayStore.shared.refreshStatuses()
        let liveIDs = Set(items.map(\.id))
        let urls = DropTrayStore.shared.items
            .filter { liveIDs.contains($0.id) && $0.status.isActionable }
            .map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else {
            model.notice = "Không có tệp hợp lệ để chia sẻ."
            return
        }
        model.notice = nil
        let picker = NSSharingServicePicker(items: urls)
        if let view = anchorView ?? panel?.contentView {
            let rect = NSRect(x: view.bounds.midX - 1, y: view.bounds.midY - 1, width: 2, height: 2)
            picker.show(relativeTo: rect, of: view, preferredEdge: .minY)
        } else {
            airDropFileURLs(urls)
        }
    }

    func airDropTrayItems(_ items: [DropTrayStore.Item]) {
        DropTrayStore.shared.refreshStatuses()
        let liveIDs = Set(items.map(\.id))
        let urls = DropTrayStore.shared.items
            .filter { liveIDs.contains($0.id) && $0.status.isActionable }
            .map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else {
            model.notice = "Không có tệp hợp lệ để chia sẻ."
            return
        }
        airDropFileURLs(urls)
    }

    func airDropFileURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) else {
            model.notice = "AirDrop không khả dụng cho các tệp này trên máy này."
            return
        }
        model.notice = nil
        service.perform(withItems: urls)
    }

    func pickAndAirDropFiles() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = true
        if openPanel.runModal() == .OK, !openPanel.urls.isEmpty {
            airDropFileURLs(openPanel.urls)
        }
    }

    func sendTrayItemsToActivePane(_ items: [DropTrayStore.Item], copy: Bool) {
        DropTrayStore.shared.refreshStatuses()
        let liveIDs = Set(items.map(\.id))
        let paths = DropTrayStore.shared.items
            .filter { liveIDs.contains($0.id) && $0.status.isActionable }
            .map(\.path)
        guard !paths.isEmpty else {
            model.notice = "Không có tệp hợp lệ để thao tác."
            return
        }
        model.notice = nil
        let started = DropTrayBrowserBridge.send(paths, copy: copy) { [weak self] completion in
            guard let self else { return }
            let failedCount = completion.failedReasons.count + completion.skippedSources.count
            if failedCount > 0 {
                self.model.notice = copy
                    ? "Một số tệp sao chép thất bại — các mục vẫn được giữ trong khay."
                    : "Một số tệp chuyển thất bại — các mục chưa chuyển vẫn được giữ trong khay."
            } else if completion.state == .cancelled {
                self.model.notice = "Thao tác đã dừng — các mục chưa chuyển vẫn được giữ trong khay."
            }
        }
        if !started {
            model.notice = FileOperationQueue.shared.lastErrorKey
                ?? "Không thể gửi sang ngăn trình duyệt hiện tại."
        }
    }

    // MARK: - Expanded Hub Keyboard (Files selection, Quick Look, Tab Switch, Esc)

    private var hubKeyMonitor: Any?
    private var escapeKeyMonitors: [Any] = []

    private func syncEscapeShortcut() {
        guard case .expanded = machine.state else {
            escapeKeyMonitors.forEach(NSEvent.removeMonitor)
            escapeKeyMonitors.removeAll()
            return
        }
        guard escapeKeyMonitors.isEmpty else { return }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard Self.isPlainEscape(event), let self, case .expanded = self.machine.state else { return event }
            let wasKey = self.panel?.isKeyWindow == true
            self.dismiss()
            return wasKey ? nil : event
        }) {
            escapeKeyMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard Self.isPlainEscape(event) else { return }
            runOnMainActor {
                guard let self, case .expanded = self.machine.state else { return }
                self.dismiss()
            }
        }) {
            escapeKeyMonitors.append(global)
        }
    }

    private nonisolated static func isPlainEscape(_ event: NSEvent) -> Bool {
        event.keyCode == 53 && !event.isARepeat &&
            event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
    }

    private func syncHubKeyboard() {
        let onClipboard = (machine.state == .expanded(.clipboard) && model.extraModule == nil)
        let onGallery = (model.extraModule == .sections)
        let composingAgent = (machine.state == .expanded(.agents) && (model.agentReplyTarget != nil || model.newWindowlessOpen))
        let wantsKeys: Bool = {
            guard case .expanded = machine.state else { return false }
            return !onClipboard && !onGallery && !composingAgent
        }()
        if wantsKeys {
            guard hubKeyMonitor == nil else { return }
            hubKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.panel?.isKeyWindow == true else { return e }
                if e.keyCode == 53, self.model.extraModule == .weather, self.weatherViewModel?.isShowingSearch == true {
                    self.weatherViewModel?.closeSearch()
                    return nil
                }
                if e.keyCode == 53, self.model.extraModule == .stocks, self.stocksViewModel?.isShowingSearch == true {
                    self.stocksViewModel?.closeSearch()
                    return nil
                }
                if self.model.extraModule == .emoji, let emoji = self.model.emoji {
                    if e.keyCode == 53 {
                        if emoji.query.isEmpty {
                            self.closeExtraModule()
                        } else {
                            emoji.clearSearch()
                        }
                        return nil
                    }
                    if e.charactersIgnoringModifiers == "f", e.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
                        emoji.focusSearchRequest += 1
                        return nil
                    }
                }
                if self.model.extraModule == .todos, let todos = self.model.todos, e.window === self.panel,
                   e.modifierFlags.intersection([.option, .control]).isEmpty {
                    let outcome = todos.handleKeyEvent(NotchTodoKeyEvent(
                        keyCode: e.keyCode,
                        command: e.modifierFlags.contains(.command),
                        shift: e.modifierFlags.contains(.shift)
                    ))
                    switch outcome {
                    case .handled: return nil
                    case .ignored: return e
                    case .dismissSurface:
                        self.closeExtraModule()
                        return nil
                    }
                }
                if self.model.extraModule == .links, let links = self.model.links {
                    if e.keyCode == 53 {
                        if links.query.isEmpty {
                            self.closeExtraModule()
                        } else {
                            links.clearSearch()
                        }
                        return nil
                    }
                    if e.charactersIgnoringModifiers == "f", e.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
                        links.focusSearchRequest += 1
                        return nil
                    }
                }
                if e.keyCode == 53, self.model.extraModule == .scratchpad {
                    if NotchScratchpadStore.shared.confirmingClear {
                        NotchScratchpadStore.shared.cancelClear()
                    } else {
                        self.closeExtraModule()
                    }
                    return nil
                }
                // Never intercept keystrokes while a text editor / field editor has focus.
                if self.panel?.firstResponder is NSTextView { return e }
                // Keyboard approval on Agents page: Return = Allow, ⌘Return = Always in session (non-high-risk).
                if e.keyCode == 36, !e.isARepeat,
                   self.machine.state == .expanded(.agents),
                   self.model.extraModule == nil,
                   self.model.agentReplyTarget == nil,
                   !self.model.newWindowlessOpen,
                   self.model.crewBoard == nil {
                    let cleanMods = e.modifierFlags.intersection([.command, .shift, .option, .control])
                    if cleanMods.isEmpty || cleanMods == .command,
                       let target = self.model.agents.first(where: {
                           if case .waitingForPermission = $0.status { return true }
                           return false
                       }),
                       case .waitingForPermission(let p) = target.status {
                        let always = (cleanMods == .command)
                            && target.agent.usesHookScript
                            && AgentRisk.assess(toolName: p.toolName, summary: p.summary)?.level != .high
                        self.answerAgent(p, of: target, allow: true, alwaysInSession: always)
                        return nil
                    }
                }
                return self.handleHubKey(e) ? nil : e
            }
        } else if let m = hubKeyMonitor {
            NSEvent.removeMonitor(m)
            hubKeyMonitor = nil
        }
    }

    private func handleHubKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags
        let onFiles = (machine.state == .expanded(.files) && model.extraModule == nil)
        guard let action = NotchHubKeyAction.decode(
            keyCode: e.keyCode,
            characters: e.charactersIgnoringModifiers,
            command: mods.contains(.command),
            shift: mods.contains(.shift),
            option: mods.contains(.option),
            control: mods.contains(.control),
            onFilesPage: onFiles
        ) else { return false }

        switch action {
        case .escape:
            if model.extraModule == .weather, weatherViewModel?.isShowingSearch == true {
                weatherViewModel?.closeSearch()
            } else if model.extraModule == .stocks, stocksViewModel?.isShowingSearch == true {
                stocksViewModel?.closeSearch()
            } else if model.extraModule != nil {
                closeExtraModule()
            } else if onFiles && !model.traySelection.isEmpty {
                model.traySelection.clear()
            } else {
                dismiss()
            }
            return true
        case .toggleMoreGallery:
            toggleSectionsGallery()
            return true
        case .switchToSlot(let slot):
            let visible = model.tabCatalog.visibleDestinations(availability: destinationAvailability)
            guard slot >= 1, slot <= visible.count else { return false }
            openResolvedDestination(visible[slot - 1])
            return true
        case .selectAll:
            model.traySelection.selectAll(DropTrayStore.shared.items.map(\.id))
            return true
        case .moveSelection(let delta, let extend):
            model.traySelection.move(delta: delta, in: DropTrayStore.shared.items.map(\.id), extend: extend)
            return true
        case .quickLook:
            let selected = selectedOrAllTrayItems(fallbackToFirst: true)
            if !selected.isEmpty { quickLookTrayItems(selected) }
            return true
        case .openSelected:
            let selected = selectedOrAllTrayItems(fallbackToFirst: true).filter { $0.status.isActionable }
            guard !selected.isEmpty else { return false }
            for item in selected.prefix(10) { NSWorkspace.shared.open(URL(fileURLWithPath: item.path)) }
            return true
        case .removeSelected:
            let ids = model.traySelection.selectedIDs
            guard !ids.isEmpty else { return false }
            let paths = DropTrayStore.shared.items.filter { ids.contains($0.id) }.map(\.path)
            DropTrayStore.shared.removePaths(paths)
            model.traySelection.prune(validIDs: Set(DropTrayStore.shared.items.map(\.id)))
            return true
        }
    }

    private func selectedOrAllTrayItems(fallbackToFirst: Bool) -> [DropTrayStore.Item] {
        let items = DropTrayStore.shared.items
        if !model.traySelection.isEmpty {
            return items.filter { model.traySelection.contains($0.id) }
        }
        if fallbackToFirst, let first = items.first { return [first] }
        return []
    }

    private func isPageAvailable(_ p: NotchSurfaceMachine.Page) -> Bool {
        switch p {
        case .files, .clipboard, .timer: return true
        case .nowPlaying: return model.nowPlayingAvailability != .off
        case .agents, .aiUsage: return model.agentsEnabled
        case .calendar: return model.calendarEnabled
        }
    }

    // MARK: Detection

    private func handle(_ type: NSEvent.EventType) {
        if (type == .leftMouseDown || type == .rightMouseDown), openedViaHotkey, state.isOpen {
            if model.isPinned || hasActiveModalOrSheet { return }
            let point = NSEvent.mouseLocation
            let insideSurface = (panel?.isVisible ?? false) && drawnFrame.insetBy(dx: -12, dy: -12).contains(point)
            let insideDetail = (detailPanel?.isVisible ?? false) && (detailPanel?.frame.contains(point) ?? false)
            let insidePopup = NSApp.windows.contains {
                $0.isVisible && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue && $0.frame.contains(point)
            }
            if !insideSurface && !insideDetail && !insidePopup {
                dismiss()
                return
            }
        }
        switch type {
        case .leftMouseDown:
            let currentCount = NSPasteboard(name: .drag).changeCount
            // Use the last idle count when a fast Finder drag already bumped changeCount before mouseDown arrived.
            let baseline = currentCount == lastIdleDragChangeCount ? currentCount : lastIdleDragChangeCount
            dragSession.pressBegan(changeCount: baseline)
            samples.removeAll()
        case .leftMouseUp:
            lastIdleDragChangeCount = NSPasteboard(name: .drag).changeCount
            hideDragSensor()
            samples.removeAll()
        case .rightMouseDown:
            return
        default:
            break
        }
        tick()
    }

    private func tick() {
        let point = NSEvent.mouseLocation
        let now = Date()
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? WindowManager.screenUnderPointer()
        let notch = Self.notch(on: screen)
        let onSurface = (panel?.isVisible ?? false)
            && drawnFrame.insetBy(dx: -12, dy: -12).contains(point)   // N1: the drawn shape, never the (larger) window

        if NSEvent.pressedMouseButtons & 1 == 1 || isDragOutActive || isDropTargeted || isDropImporting {
            // Never collapse mid-drag — the drag may come back; the leave clock restarts after the release.
            leftAt = nil; graceWork?.cancel(); graceWork = nil
            zoneEnteredAt = nil; dwellWork?.cancel(); dwellWork = nil
            guard NSEvent.pressedMouseButtons & 1 == 1, !isDragOutActive else {
                hideDragSensor()
                return
            }
            guard model.extraModule != .imageConvert else {
                hideDragSensor()
                return
            }
            // Neither drag trigger on ⇒ nothing to decide, so never touch the drag pasteboard (a
            // pasteboard-server round trip) on the user's window and text drags.
            let s = settings
            guard s.dragIntoNotchOpens || s.shakeOpens else {
                hideDragSensor()
                return
            }
            // Arm the transparent NSDraggingDestination sensor at the Notch while collapsed so
            // Finder Desktop icon drags (which only publish file URLs upon hitting a real drop target)
            // trigger `draggingEntered(_:)` and immediately open the Drop Tray.
            if s.dragIntoNotchOpens, !state.isOpen, pointerScreenCanOpenSurface(screen) {
                armDragSensor(on: screen, notch: notch)
            } else {
                hideDragSensor()
            }
            let pb = NSPasteboard(name: .drag)
            guard dragSession.carriesFiles(now: now, changeCount: { pb.changeCount },
                                           types: { (pb.types ?? []).map(\.rawValue) }) else { return }
            guard pointerScreenCanOpenSurface(screen) else { return }
            samples.append((point, now))
            let cutoff = now.addingTimeInterval(-0.6)          // keep ~0.6 s of movement for the shake
            samples.removeAll { $0.time < cutoff }
            if NotchSurfaceLayout.dragZone(notch: notch, screen: screen.frame).contains(point) {
                hideDragSensor()
                if !state.isOpen { surfaceScreen = resolveSurfaceScreen(pointerScreen: screen, busy: false) ?? screen }
                dispatch(.fileDragInZone)
            } else if detectShake() {        // the machine ignores a shake while already expanded
                hideDragSensor()
                samples.removeAll()
                shakePoint = point
                if !state.isOpen { surfaceScreen = resolveSurfaceScreen(pointerScreen: screen, busy: false) ?? screen }
                dispatch(.shake)
            }
            return
        }
        hideDragSensor()

        if !state.isOpen, !onSurface, zoneEnteredAt == nil,
           !NotchSurfaceLayout.mayHitCollapsedHover(point: point, screen: screen.frame, notch: notch) {
            pointerOnAgentEdge = false
            return
        }

        let wingProj = collapsedProjection
        let zone = NotchSurfaceLayout.hoverZone(notch: notch, screen: screen.frame, itemCount: wingProj.itemCount,
                                                nowPlayingActive: wingProj.nowPlayingActive,
                                                timerActive: wingProj.timerActive, agentActive: wingProj.agentActive,
                                                agentBusy: wingProj.agentBusy, agentCount: wingProj.agentCount,
                                                agentKindCount: wingProj.agentKindCount,
                                                visible: screen.visibleFrame,
                                                pillShown: pillOnPlainScreens && wingProj.isVisible && machine.state == .collapsed)
        let wings = NotchSurfaceLayout.wingItems(itemCount: wingProj.itemCount, timerActive: wingProj.timerActive,
                                                 nowPlayingActive: wingProj.nowPlayingActive, agentActive: wingProj.agentActive,
                                                 agentBusy: wingProj.agentBusy, agentCount: wingProj.agentCount,
                                                 agentKindCount: wingProj.agentKindCount)
        pointerOnAgentEdge = NotchSurfaceLayout.agentEdgeRect(notch: notch, left: wings.left, right: wings.right)?.contains(point) ?? false
        if zone.contains(point), pointerScreenCanOpenSurface(screen) {
            leftAt = nil; graceWork?.cancel(); graceWork = nil
            if zoneEnteredAt == nil {
                zoneEnteredAt = now
                armRetick(after: settings.hoverDwell, slot: \.dwellWork)
            }
            if !state.isOpen { surfaceScreen = resolveSurfaceScreen(pointerScreen: screen, busy: false) ?? screen }
            dispatch(.hoverInZone(since: zoneEnteredAt ?? now))
            return
        }
        if zone.contains(point), !state.isOpen { return }
        zoneEnteredAt = nil; dwellWork?.cancel(); dwellWork = nil

        if onSurface {
            leftAt = nil; graceWork?.cancel(); graceWork = nil
            dispatch(.pointerOnSurface)
            return
        }
        guard state.isOpen else { return }
        if leftAt == nil {
            leftAt = now
            armRetick(after: settings.leaveGrace, slot: \.graceWork)
        }
        dispatch(.pointerAway(since: leftAt ?? now))
    }

    /// Dwell and grace are decided by the machine from timestamps, but the pointer may simply stop
    /// moving — so ONE one-shot item re-runs `tick()` once the interval has elapsed. It is cancelled
    /// the moment the pointer leaves the state that armed it.
    private func armRetick(after seconds: TimeInterval,
                           slot: ReferenceWritableKeyPath<NotchSurfaceController, DispatchWorkItem?>) {
        self[keyPath: slot]?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        self[keyPath: slot] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.03, execute: work)
    }

    private func cancelWork() {
        zoneEnteredAt = nil; leftAt = nil
    }

    /// A shake is N horizontal direction reversals with enough travel.
    private func detectShake() -> Bool {
        guard samples.count >= 6 else { return false }
        var reversals = 0
        var lastSign = 0
        for i in 1..<samples.count {
            let dx = samples[i].point.x - samples[i - 1].point.x
            guard abs(dx) > 6 else { continue }
            let sign = dx > 0 ? 1 : -1
            if lastSign != 0, sign != lastSign { reversals += 1 }
            lastSign = sign
        }
        return reversals >= reversalsNeeded
    }

    private static func notch(on screen: NSScreen) -> CGRect {
        NotchSurfaceLayout.notch(screen: screen.frame,
                                 auxLeft: screen.auxiliaryTopLeftArea,
                                 auxRight: screen.auxiliaryTopRightArea)
    }

    /// The badge prefers a screen that HAS a notch: on a notch-less screen there is nothing to hang it from.
    private static var notchedScreen: NSScreen? {
        NSScreen.screens.first { $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil }
    }

    private static func displayID(for screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private var surfaceIsBusy: Bool {
        machine.state != .collapsed || machine.taskRunning || model.agentReplyTarget != nil || model.newWindowlessOpen
    }

    private func resolveSurfaceScreen(pointerScreen: NSScreen? = nil, busy: Bool) -> NSScreen? {
        let screens = NSScreen.screens
        let displays = screens.compactMap { screen -> NotchDisplayTargetRules.Display? in
            guard let id = Self.displayID(for: screen) else { return nil }
            return NotchDisplayTargetRules.Display(
                id: id,
                isMain: screen == NSScreen.screens.first,
                hasPhysicalNotch: screen.auxiliaryTopLeftArea != nil && screen.auxiliaryTopRightArea != nil
            )
        }
        let activeID = surfaceScreen.flatMap(Self.displayID(for:))
        let resolution = NotchDisplayTargetRules.resolve(
            target: NotchDisplayTargetRules.Target.parse(displayTargetRaw),
            selectedDisplayID: selectedDisplayID,
            displays: displays,
            pointerDisplayID: pointerScreen.flatMap(Self.displayID(for:)),
            activeDisplayID: busy ? activeID : nil,
            busy: busy
        )
        guard let id = resolution?.displayID else { return nil }
        return screens.first { Self.displayID(for: $0) == id }
    }

    /// A fixed display policy only accepts hover/drag triggers on its resolved target. Automatic mode
    /// continues to follow the pointer, while an open surface keeps its current display until it closes.
    private func pointerScreenCanOpenSurface(_ pointerScreen: NSScreen) -> Bool {
        guard let target = resolveSurfaceScreen(pointerScreen: pointerScreen, busy: surfaceIsBusy),
              let pointerID = Self.displayID(for: pointerScreen),
              let targetID = Self.displayID(for: target) else { return false }
        return pointerID == targetID
    }

    // MARK: Machine → screen

    private func dispatch(_ event: NotchSurfaceMachine.Event) {
        if case .openExtra(let extra) = event {
            switch extra {
            case .home:
                if model.dashboardLayout.enabled.contains(.todos) { _ = ensureTodosModel() }
                AppLauncher.shared.warmUpInBackground()
            case .websiteAnalytics: _ = ensureWebsiteAnalyticsViewModel()
            case .emoji: _ = ensureEmojiModel()
            case .links: _ = ensureLinksModel()
            case .imageConvert: _ = ensureImageConvertModel()
            case .todos: _ = ensureTodosModel()
            case .shortcuts: _ = ensureShortcutsStore()
            default: break
            }
        }
        let openStart = !loggedFirstIslandOpen ? ContinuousClock.now : nil
        let before = machine
        machine.handle(event, settings: settings, now: Date())
        guard machine != before else { return }
        state = machine.state
        model.extraModule = machine.activeExtra
        if before.activeExtra == .settings, machine.activeExtra != .settings {
            notchSettingsReturnDestination = nil
        }
        if before.activeExtra == .home, machine.activeExtra != .home {
            model.isEditingDashboard = false
        }
        if before.activeExtra == .message, machine.activeExtra != .message {
            NotchMessageModel.shared.isInputFocused = false
        }
        if before.activeExtra == .localChat, machine.activeExtra != .localChat {
            NotchLocalChatModel.shared.handleTabDisabled()
        }
        if before.activeExtra == .todos, machine.activeExtra != .todos {
            model.todos?.endTransientState()
        }
        if before.activeExtra == .shortcuts, machine.activeExtra != .shortcuts {
            model.shortcuts?.onCloseOrTabSwitch()
        }
        if before.activeExtra == .imageConvert, machine.activeExtra != .imageConvert {
            model.imageConvert?.handleSurfaceClosed()
        }
        model.showingAllHiddenRecovery = machine.showingAllHiddenRecovery
        let wasExpanded: Bool = { if case .expanded = before.state { return true }; return false }()
        let isExpanded: Bool = { if case .expanded = machine.state { return true }; return false }()
        if !wasExpanded && isExpanded {
            model.clipboard.targetPID = captureClipboardTargetPIDOnOpen(existing: model.clipboard.targetPID)
        }
        if isExpanded {
        } else {
            model.traySelection.clear()
            model.isPinned = false
            model.isEditingDashboard = false
            openedViaHotkey = false
            if wasExpanded {
                model.clipboard.targetPID = nil
                // When collapsing while Dynamic Island wings keep the panel visible, ordering out first
                // forces WindowServer to return keyWindow to the user's underlying app before `render()`
                // re-shows the collapsed wing passively via `orderFrontRegardless()`.
                if panel?.isKeyWindow == true {
                    panel?.orderOut(nil)
                }
            }
        }
        if case .itemsChanged = event {
            model.traySelection.prune(validIDs: Set(DropTrayStore.shared.items.map(\.id)))
        }
        if case .expanded(let p) = machine.state, machine.activeExtra == nil, !machine.showingAllHiddenRecovery {
            lastHubPage = p   // N2: for "Trang mở lần cuối"
            if p == .files { DropTrayStore.shared.refreshStatuses() }
        }
        let pageVisible = machine.activeExtra == nil && !machine.showingAllHiddenRecovery
        CalendarGlanceMonitor.shared.setPageOpen(pageVisible && machine.state == .expanded(.calendar))   // N4: the minute ticker only while shown
        // §3b #37 / P2: the usage scan runs only while the Agents page or the AI usage tool is on screen.
        AgentUsageMonitor.shared.setPageOpen(pageVisible && (machine.state == .expanded(.agents) || machine.state == .expanded(.aiUsage)))
        AgentSessionMonitor.shared.setAgentsPageOpen(pageVisible && machine.state == .expanded(.agents))
        if !(pageVisible && machine.state == .expanded(.agents)), model.agentReplyTarget != nil { endAgentReply() }   // P6: leaving the page ends composing
        if !(pageVisible && machine.state == .expanded(.agents)), model.newWindowlessOpen { cancelNewWindowless() }   // P7a: same for the composer
        render()
        if !loggedFirstIslandOpen, let start = openStart, case .expanded(let page) = machine.state {
            loggedFirstIslandOpen = true
            let elapsed = ContinuousClock.now - start
            let ms = elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            Self.perfLog.info("island_first_open page=\(page.rawValue, privacy: .public) ms=\(ms)")
        }
        if machine.activeExtra == .todos, before.activeExtra != .todos {
            ensurePanelKeyForKeyboard()
        }
        syncWeatherLifecycle()
        syncEscapeShortcut()
        syncClipboardKeyboard()
        syncGalleryKeyboard()
        syncHubKeyboard()
        syncAgentReplyKeyboard()
        syncHubSwipe()
        syncNowPlayingTicker()
        syncWaveform()
        // A notice held while the hub was open comes back now.
        if machine.state.isIdle, activityQueue.resume() != nil { showCurrentActivity() }
    }

    /// §3b #21 — the tap runs only while a waveform is on screen (the Now Playing page, or the peek showing the track).
    func syncWaveform() {
        let onNowPlaying = machine.state == .expanded(.nowPlaying) && machine.activeExtra == nil && !machine.showingAllHiddenRecovery
        let shown = onNowPlaying || (machine.state == .peek && machine.itemCount == 0 && model.tabCatalog.isEnabled(.nowPlaying))
        AudioTapMonitor.shared.update(waveformVisible: shown)
    }

    // MARK: - D1 #43: two-finger swipe over the tab band changes page

    private var swipeMonitor: Any?
    private var swipe = NotchPages.SwipeAccumulator()

    /// A LOCAL scroll-wheel monitor only while the hub is open. Scroll events reach the window under the
    /// pointer whether or not it is key, so the local monitor sees them without making the panel key.
    /// Only the top band changes the active page on swipe. The bottom tab strip
    /// and page scrollers need their own horizontal scroll events.
    private func syncHubSwipe() {
        if case .expanded = machine.state {
            guard swipeMonitor == nil else { return }
            swipe.reset()
            swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self, let panel = self.panel, e.window === panel else { return e }
                if e.phase == .ended || e.phase == .cancelled || e.momentumPhase == .ended { self.swipe.reset(); return e }
                let drawnTop = self.drawnFrame.maxY - panel.frame.minY          // N1: the drawn shape's top, in window space
                let metrics = NotchSurfaceLayout.Metrics.standard
                let headerHeight: CGFloat = self.model.notchSize.height > 0
                    ? max(self.model.notchSize.height, metrics.bandHeight) + 2
                    : metrics.plainHeaderHeight + 2
                let inHeader = e.locationInWindow.y >= drawnTop - headerHeight
                let inHorizontalBounds = e.locationInWindow.x >= (self.drawnFrame.minX - panel.frame.minX)
                    && e.locationInWindow.x <= (self.drawnFrame.maxX - panel.frame.minX)
                guard inHorizontalBounds, inHeader, abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) else { return e }
                if let dir = self.swipe.feed(deltaX: e.scrollingDeltaX),
                   self.machine.activeExtra == nil,
                   !self.machine.showingAllHiddenRecovery,
                   case .expanded(let page) = self.machine.state,
                   let next = NotchPages.swipeTarget(
                       from: page,
                       direction: dir,
                       pages: self.model.tabCatalog.visibleLegacyPages(availability: self.destinationAvailability)
                   ) {   // P1: the dots are the sequence; a tool or hidden tab does not swipe
                    self.switchPage(next)
                }
                return nil
            }
        } else if let m = swipeMonitor {
            NSEvent.removeMonitor(m)
            swipeMonitor = nil
        }
    }

    // MARK: - Now Playing (B6)

    // MARK: - Calendar glance (N4)

    private func calendarChanged() {
        let m = CalendarGlanceMonitor.shared
        model.calendarEvents = m.events + m.reminders
        model.calendarAccess = m.eventAccess
        model.calendarHidesAllDay = m.hidesAllDay
    }

    func requestCalendarAccess() { CalendarGlanceMonitor.shared.requestAccess() }
    func openCalendar(on day: Date) { CalendarGlanceMonitor.shared.openCalendarApp(on: day) }

    // MARK: - AI agent sessions (N3)

    /// The monitor rebuilt its sessions: mirror them and redraw (the tab badge counts those waiting for you).
    private func agentsChanged() {
        model.agents = AgentSessionMonitor.shared.sessions
        model.recentAgents = AgentSessionMonitor.shared.recent
        refreshAgentHookStatus()      // OpenCode found / missing is learnt when its monitor starts
        // P6: the session being replied to left the list — end composing, or `Settings.composing` would hold the hub open
        // with no compose bar (and no ✕) on screen.
        // P7a: a conversation whose session left the list closes too — otherwise it reopens by itself when the row returns.
        if let id = model.windowlessConversation, !model.agents.contains(where: { $0.listID == id }) { model.windowlessConversation = nil }
        // P7b review: a board whose crew is gone (forgotten from Settings, say) closes instead of lingering as state.
        if let id = model.crewBoard, !CrewManager.shared.crews.contains(where: { $0.id == id }) { model.crewBoard = nil }
        if let id = model.agentReplyTarget, !model.agents.contains(where: { $0.listID == id }) { endAgentReply(); return }
        render()
    }

    func refreshAgentHookStatus() {
        model.agentHookInstalled = AgentSessionMonitor.shared.anyHookInstalled
        model.agentsEnabled = AgentSessionMonitor.shared.isEnabled
        model.openCodeOn = OpenCodeMonitor.shared.isEnabled
        model.openCodeMissing = OpenCodeMonitor.shared.state == .binaryMissing
    }

    func answerAgent(_ p: AgentSession.PendingPermission, of session: AgentSession, allow: Bool, alwaysInSession: Bool = false) {
        AgentSessionMonitor.shared.answer(p, of: session, allow: allow, alwaysInSession: alwaysInSession)
    }

    /// P2: the AI usage tool's "set up %" link — the statusLine install lives on the Agent AI settings page (P3)
    /// (installing edits ~/.claude/settings.json, so it is a deliberate button there, never a switch on the notch).
    func openAgentSettings() {
        openUnifiedSettings(destination: .aiAgents)
    }

    func openAgentTerminal(_ session: AgentSession) {
        AgentSessionMonitor.shared.openTerminal(of: session)
    }

    // MARK: - Replies to agent sessions (P6)

    private var agentReplyKeyMonitor: Any?

    /// "Nhắn" on a row: the reply field opens under the list and takes the keyboard. The panel becomes key WITHOUT
    /// `NSApp.activate` (the clipboard page's rule); the hub stays open while composing (`Settings.composing`).
    func beginAgentReply(_ session: AgentSession) {
        model.agentReplyTarget = session.listID
        model.agentReplyText = ""
        render()
        syncAgentReplyKeyboard()
        model.agentReplyFocus += 1
    }

    func endAgentReply() {
        model.agentReplyTarget = nil
        model.agentReplyText = ""
        syncAgentReplyKeyboard()
        render()
    }

    /// Return in the field / the send button.
    func sendAgentReply() {
        guard let id = model.agentReplyTarget, let s = model.agents.first(where: { $0.listID == id }) else { endAgentReply(); return }
        guard AgentTalk.clean(model.agentReplyText) != nil else { return }     // Return on an empty field keeps it open
        AgentTalkSender.shared.send(model.agentReplyText, to: s)
        endAgentReply()
    }

    func cancelQueuedReply(_ session: AgentSession) { AgentTalkSender.shared.cancelQueued(for: session) }

    private func agentRepliesChanged() {
        model.agentReplyStatus = AgentTalkSender.shared.status
        model.agentReplyQueued = Set(AgentTalkSender.shared.outbox.keys)
        render()
    }

    /// Esc ends composing (a reply, or the P7a "new windowless session" composer). A LOCAL monitor is enough: it only
    /// matters while our panel is key.
    private func syncAgentReplyKeyboard() {
        if model.agentReplyTarget != nil || model.newWindowlessOpen, machine.state == .expanded(.agents) {
            panel?.makeKeyAndOrderFront(nil)
            guard agentReplyKeyMonitor == nil else { return }
            agentReplyKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.panel?.isKeyWindow == true,
                      self.model.agentReplyTarget != nil || self.model.newWindowlessOpen else { return e }
                if e.keyCode == 53 {                                                   // Esc
                    if self.model.agentReplyTarget != nil { self.endAgentReply() } else { self.cancelNewWindowless() }
                    return nil
                }
                return e
            }
        } else if let m = agentReplyKeyMonitor {
            NSEvent.removeMonitor(m)
            agentReplyKeyMonitor = nil
        }
    }

    // MARK: - Windowless sessions (P7a)

    /// The conversation of a hosted session (its rows come from `WindowlessSessionManager`, read by the view).
    func openConversation(_ session: AgentSession) {
        model.windowlessConversation = session.listID
        render()
    }

    func closeConversation() {
        if let id = model.windowlessConversation, model.agentReplyTarget == id { endAgentReply() }
        model.windowlessConversation = nil
        render()
    }

    /// "+" on the Agents page: a folder from the ones offered, an optional first message, Start.
    func beginNewWindowless() {
        if model.agentReplyTarget != nil { endAgentReply() }
        let live = model.agents.compactMap(\.cwd)
        let recent = model.recentAgents.compactMap(\.cwd)
        model.newWindowlessFolders = WindowlessSessionManager.shared.folderChoices(extra: live + recent)
        model.newWindowlessFolder = model.newWindowlessFolders.first
        model.newWindowlessText = ""
        model.windowlessNotice = nil
        model.windowlessNoticeDetail = nil
        model.newWindowlessOpen = true
        render()
        syncAgentReplyKeyboard()
        model.newWindowlessFocus += 1
    }

    /// The launch started from the composer or a recent row; Hủy/Esc cancels it before the process starts (review).
    private var windowlessTask: Task<Void, Never>?

    func cancelNewWindowless() {
        windowlessTask?.cancel()
        windowlessTask = nil
        model.newWindowlessOpen = false
        model.newWindowlessText = ""
        model.windowlessStarting = false
        syncAgentReplyKeyboard()
        render()
    }

    /// Start: a Claude Code session in the folder picked, the message as its first turn (none ⇒ it waits for one).
    func startNewWindowless() {
        guard !model.windowlessStarting, let path = model.newWindowlessFolder else { return }
        let text = model.newWindowlessText
        model.windowlessStarting = true
        model.windowlessNotice = nil
        render()
        windowlessTask = Task { @MainActor in
            do {
                let agent = model.newWindowlessAgent
                let folder = URL(fileURLWithPath: path)
                let id = agent == .codex
                    ? try await WindowlessSessionManager.shared.startCodex(folder: folder, firstMessage: text)
                    : try await WindowlessSessionManager.shared.startClaude(folder: folder, firstMessage: text)
                windowlessTask = nil
                model.windowlessStarting = false
                cancelNewWindowless()
                model.windowlessConversation = "\(agent.rawValue):\(id)"
                render()
            } catch let e as WindowlessSessionManager.StartError {
                windowlessTask = nil
                model.windowlessStarting = false
                model.windowlessNotice = e.key
                model.windowlessNoticeDetail = e.detail
                render()
            } catch is CancellationError {
                windowlessTask = nil                       // backed out: nothing to report
            } catch {
                windowlessTask = nil
                model.windowlessStarting = false
                model.windowlessNotice = WindowlessSessionManager.StartError.launchFailed("").key
                model.windowlessNoticeDetail = error.localizedDescription
                render()
            }
        }
    }

    /// "Phiên gần đây": reopen a Claude Code conversation windowless, in its folder.
    func resumeWindowless(_ entry: AgentRecent.Entry) {
        guard entry.agent == .claude, let cwd = entry.cwd else { return }
        windowlessTask?.cancel()
        windowlessTask = Task { @MainActor in
            do {
                try await WindowlessSessionManager.shared.resumeClaude(sessionID: entry.sessionID, folder: URL(fileURLWithPath: cwd),
                                                                       liveSessions: AgentSessionMonitor.shared.sessions)
                model.windowlessConversation = "\(AgentKind.claude.rawValue):\(entry.sessionID.lowercased())"
                render()
            } catch let e as WindowlessSessionManager.StartError {
                model.windowlessNotice = e.key
                model.windowlessNoticeDetail = e.detail
                render()
            } catch {}
        }
    }

    func interruptWindowless(_ session: AgentSession) { WindowlessSessionManager.shared.interrupt(session.id) }
    func stopWindowless(_ session: AgentSession) { WindowlessSessionManager.shared.stop(session.id) }
    func forgetWindowless(_ session: AgentSession) {
        if model.windowlessConversation == session.listID { closeConversation() }
        WindowlessSessionManager.shared.forget(session.id)
    }

    /// P5c — an agent notice, unless the person is already looking at the Agents page (the row is right there).
    /// P7b — the crew reached its message-hop cap and paused: say so even while the person is elsewhere.
    func presentCrewNotice(crewID: String) {
        guard let crew = CrewManager.shared.crews.first(where: { $0.id == crewID }) else { return }
        let detail = "\(crew.relay.relays)\(L10n.t(" chặng tin")) · \((crew.folder as NSString).lastPathComponent)"
        present(LiveActivity.Item(kind: .agent, symbol: "pause.circle.fill", titleKey: "Crew tạm dừng — chờ bạn",
                                  detail: detail, tint: .warning, duration: 8, buttons: [.openAgents]))
    }

    /// P7b — the crew board on the Agents page (nil = the list).
    func openCrew(_ crewID: String) {
        model.windowlessConversation = nil
        model.crewBoard = crewID
        // P7b review: a reply being composed for another session would otherwise stay pinned under the board.
        if model.agentReplyTarget != nil { endAgentReply(); return }
        render()
    }

    func closeCrew() {
        model.crewBoard = nil
        render()
    }

    /// The crew is being forgotten elsewhere (Settings): close its board if the notch shows it.
    func closeCrewIfShowing(_ crewID: String) {
        if model.crewBoard == crewID { closeCrew() }
    }

    func presentAgentNotice(_ item: LiveActivity.Item) {
        guard machine.state != .expanded(.agents) else { return }
        present(item)
    }

    /// P5c — "Phiên gần đây" on the notch's empty Agents page: copy the command that reopens a session.
    func copyResumeCommand(_ entry: AgentRecent.Entry) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(entry.resumeCommand, forType: .string)
    }

    private var nowPlayingTicker: Timer?

    /// The helper reported something (or went away): mirror it into the model, let the machine
    /// re-decide (a peek that showed only the track collapses when it ends), and redraw — the
    /// collapsed badge appears or disappears with the track.
    private func nowPlayingChanged() {
        let m = NowPlayingMonitor.shared
        model.nowPlaying = m.liveSnapshot          // nil unless the helper is alive (review 2026-10-11)
        model.nowPlayingArtwork = m.liveArtwork
        model.nowPlayingAvailability = m.availability
        let app = m.playerApp
        model.nowPlayingAppName = app?.localizedName
        model.nowPlayingAppIcon = app?.icon
        model.nowPlayingPosition = m.snapshot.flatMap { NowPlaying.position(of: $0, at: Date()) }
        dispatch(.itemsChanged(count: machine.itemCount))
        render()
        syncNowPlayingTicker()
        syncWaveform()                              // §3b #21: a new pid, or play/pause
    }

    /// A 1 s ticker exists ONLY while the Now Playing page is open and the track is moving — it drives
    /// the progress bar from the last report (the helper never ticks). Otherwise none.
    private func syncNowPlayingTicker() {
        let wanted = machine.state == .expanded(.nowPlaying) && model.nowPlaying?.playing == true
        if wanted, nowPlayingTicker == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let s = self.model.nowPlaying else { return }
                    self.model.nowPlayingPosition = NowPlaying.position(of: s, at: Date())
                }
            }
            RunLoop.main.add(t, forMode: .common)
            nowPlayingTicker = t
        } else if !wanted, let t = nowPlayingTicker {
            t.invalidate(); nowPlayingTicker = nil
        }
    }

    func nowPlayingCommand(_ c: NowPlayingMonitor.Command) { NowPlayingMonitor.shared.send(c) }
    // N8
    func nowPlayingSeek(to seconds: Double) {
        NowPlayingMonitor.shared.seek(to: seconds)
        model.nowPlayingPosition = seconds          // the helper's next notification confirms; until then the slider stays put
    }
    func nowPlayingShuffle(_ m: NowPlaying.ShuffleMode) { NowPlayingMonitor.shared.setShuffle(m) }
    func nowPlayingRepeat(_ m: NowPlaying.RepeatMode) { NowPlayingMonitor.shared.setRepeat(m) }

    func openPlayer() { NowPlayingMonitor.shared.openPlayer() }

    // MARK: - Clipboard page (B5; D0: the ⌘⇧V shelf lives here)

    private var clipboardKeyMonitor: Any?
    private var isPastingFromNotch = false
    private let quickLook = ClipboardQLController()

    private var hasRegularOwnWindowVisible: Bool {
        NSApp.isActive && NSApp.windows.contains { $0.isVisible && !($0 is NSPanel) }
    }

    private func captureClipboardTargetPIDOnOpen(existing: pid_t?) -> pid_t? {
        let mine = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NotchClipboardRules.capturedTargetPIDOnOpen(
            existingSessionPID: existing,
            frontmostPID: frontPID,
            lastExternalPID: ClipboardManager.shared.lastExternalPID,
            ownPID: mine,
            hasKeyRegularOwnWindow: hasRegularOwnWindowVisible
        )
    }

    private func currentClipboardPasteTarget() -> NotchClipboardRules.PasteTarget {
        let mine = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NotchClipboardRules.resolvePasteTarget(
            sessionTargetPID: model.clipboard.targetPID,
            frontmostPID: frontPID,
            lastExternalPID: ClipboardManager.shared.lastExternalPID,
            ownPID: mine,
            hasKeyRegularOwnWindow: hasRegularOwnWindowVisible
        )
    }

    /// The surface's master switch, for the ⌘⇧V router in `ClipboardShelfController`.
    var isEnabled: Bool { enabled }

    /// ⌘⇧V, routed here while `clipboard.hotkeySurface` is "notch": toggles the clipboard page. The app
    /// to paste back into is captured NOW, before anything appears (the shelf's `targetPID` rule);
    /// pressing the hotkey from inside XFinder falls back to the last external app (or XFinder's own regular window).
    func toggleClipboardFromHotkey() {
        if case .expanded(.clipboard) = state { dismiss(); return }
        let pid = captureClipboardTargetPIDOnOpen(existing: nil)
        model.clipboard.beginSession(lockOn: ClipboardShelfController.shared.touchIDLockEnabled, targetPID: pid)
        openedViaHotkey = true
        leftAt = nil; graceWork?.cancel(); graceWork = nil
        reveal(page: .clipboard)
    }

    /// The clipboard page needs typing (its search field) and the keys the shelf had. The panel becomes
    /// key WITHOUT `NSApp.activate` (which would raise every XFinder window); `orderOut` on collapse
    /// gives the keyboard back. A LOCAL monitor is enough: the keys matter only while our panel is key.
    private func syncClipboardKeyboard() {
        if case .expanded(.clipboard) = machine.state, model.extraModule == nil {
            guard clipboardKeyMonitor == nil else { return }
            model.clipboard.armLock(ClipboardShelfController.shared.touchIDLockEnabled)
            panel?.makeKeyAndOrderFront(nil)
            clipboardKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.panel?.isKeyWindow == true else { return e }
                return self.handleClipboardKey(e) ? nil : e
            }
        } else if let m = clipboardKeyMonitor {
            NSEvent.removeMonitor(m)
            clipboardKeyMonitor = nil
        }
    }

    /// Esc · ←/→/↑/↓ · Return (⇧ = plain text) · Space Quick Look (unless typing) · ⌘1–9 scope ·
    /// ⌘P pin · ⌘⌫ delete · ⌘F search — the shelf's table, on the grid. Returns true when consumed.
    private func handleClipboardKey(_ e: NSEvent) -> Bool {
        let m = model.clipboard
        let cmd = e.modifierFlags.contains(.command), shift = e.modifierFlags.contains(.shift)
        let locked = ClipboardShelfController.shared.touchIDLockEnabled && !m.unlocked
        if e.keyCode == 53 {                                                      // Esc: clear the search first, then close
            if !m.query.isEmpty, !locked { m.query = "" } else { dismiss() }
            return true
        }
        if locked { return false }
        let items = m.items(from: ClipboardManager.shared)
        if cmd, let slot = NotchClipboardRules.slot(forKeyCode: e.keyCode) {
            let boards = ClipboardManager.shared.pinboards.filter { !$0.isBuiltIn }.map(\.id)
            if let s = NotchClipboardRules.scope(forSlot: slot, boardIDs: boards) { m.scope = s; m.selectedID = nil }
            return true
        }
        switch e.keyCode {
        case 123: m.move(.left, in: items); return true
        case 124: m.move(.right, in: items); return true
        case 126: m.move(.up, in: items); return true
        case 125: m.move(.down, in: items); return true
        case 36:                                                                  // Return
            guard let r = m.selected(in: items) else { return false }
            pasteFromClipboardPage(r, plainText: shift); return true
        case 49 where !m.searchFocused:                                           // Space
            if let r = m.selected(in: items) { quickLook(r) }
            return true
        case 35 where cmd:                                                        // ⌘P
            if let r = m.selected(in: items) { ClipboardManager.shared.togglePin(r.id) }
            return true
        case 51 where cmd:                                                        // ⌘⌫
            if let r = m.selected(in: items) { deleteFromClipboardPage(r) }
            return true
        case 3 where cmd:                                                         // ⌘F
            m.focusSearchRequest += 1; return true
        default: return false
        }
    }

    /// Whether the shelf's event tap is alive — the Paste Stack can then intercept ⌘V system-wide.
    /// (The tap stays with `ClipboardShelfController` on purpose: it is the engine, the shelf panel is
    /// only one of its two surfaces.)
    var pasteStackInterceptsCommandV: Bool { ClipboardShelfController.shared.tapIsLive }

    /// Paste into the app the user came from and get out of the way. Without Accessibility (or
    /// with auto-paste off) the item is copied and the page says to press ⌘V — never a silent nothing.
    /// D4: a locked clip cannot be pasted, previewed, spoken or edited from the notch — it opens the
    /// Library at its board instead (the only place that can prompt Touch ID and show it).
    func openLibraryForLocked(_ record: ClipboardRecord) {
        if let boardID = record.lockedBoardID {
            ClipboardLibraryStore.shared.query.scope = .board(boardID)
        }
        openUnifiedSettings(destination: .clipboard)
    }

    func pasteFromClipboardPage(_ record: ClipboardRecord, plainText: Bool = false) {
        guard !record.isLocked else { openLibraryForLocked(record); return }
        let target = currentClipboardPasteTarget()
        ClipboardManager.shared.incrementUsage(record.id)
        if ClipboardShelfController.shared.autoPasteAfterSelection, WindowManager.isTrusted, target != .none {
            isPastingFromNotch = true
            dismiss()
            panel?.orderOut(nil)
            _ = ClipboardPasteEngine.paste(record: record, toTarget: target, plainText: plainText) { [weak self] in
                guard let self else { return }
                self.isPastingFromNotch = false
                self.render()
            }
        } else {
            ClipboardPasteEngine.writeToPasteboard(record: record, plainText: plainText)
            ClipboardSounds.playCopy()
            model.clipboard.notice = "Đã sao chép — dán bằng ⌘V."
        }
    }

    func pasteNextFromStack() {
        guard ClipboardManager.shared.pasteStack.active,
              let next = ClipboardManager.shared.pasteStack.popNext() else { return }
        let target = currentClipboardPasteTarget()
        ClipboardManager.shared.incrementUsage(next.id)
        if WindowManager.isTrusted, target != .none {
            isPastingFromNotch = true
            dismiss()
            panel?.orderOut(nil)
            _ = ClipboardPasteEngine.paste(record: next, toTarget: target) { [weak self] in
                guard let self else { return }
                self.isPastingFromNotch = false
                self.render()
            }
        } else {
            ClipboardPasteEngine.writeToPasteboard(record: next)
            ClipboardSounds.playCopy()
            model.clipboard.notice = "Đã sao chép — dán bằng ⌘V."
        }
    }

    /// Space: the system Quick Look panel for clips that have a file (images, files, long text payloads).
    /// A short text clip has nothing to preview and says so, instead of a silent key press.
    func quickLook(_ record: ClipboardRecord) {
        guard !record.isLocked else { openLibraryForLocked(record); return }   // the payload path IS the sealed envelope
        if let path = record.payloadPath ?? record.thumbnailPath, FileManager.default.fileExists(atPath: path) {
            quickLook.present(url: URL(fileURLWithPath: path))
        } else {
            model.clipboard.notice = "Mục này không có tệp để xem nhanh."
        }
    }

    /// ⌘⌫ / "Xóa": remove the record and keep the selection on the card that slid into its place.
    func deleteFromClipboardPage(_ record: ClipboardRecord) {
        let before = model.clipboard.items(from: ClipboardManager.shared)
        let index = before.firstIndex { $0.id == record.id } ?? 0
        ClipboardManager.shared.deleteRecord(record.id)
        let after = model.clipboard.items(from: ClipboardManager.shared)
        if let i = NotchClipboardRules.selectionAfterDeleting(index: index, newCount: after.count) {
            model.clipboard.selectedID = after[i].id
        } else {
            model.clipboard.selectedID = nil
        }
    }

    /// OCR text of an image clip (or any text) → the pasteboard; the monitor records it as a new clip.
    func copyText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString(text, forType: .string)
        ClipboardSounds.playCopy()
        model.clipboard.notice = "Đã sao chép kết quả."
    }

    /// `clipboard.touchIDLock`: Touch ID or the login password, once per opening of the page. A Mac
    /// without biometrics that cannot evaluate the policy is not locked out — the shelf's rule.
    func unlockClipboard() {
        let context = LAContext()
        var error: NSError?
        let reason = L10n.t("Xác thực bằng Touch ID hoặc mật khẩu để xem lịch sử clipboard")
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            model.clipboard.unlocked = true
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            Task { @MainActor in if success { NotchSurfaceController.shared.model.clipboard.unlocked = true } }
        }
    }

    /// "Tạo bảng ghim mới": boards are made on the Cài đặt Clipboard page (one place, not an overlay
    /// inside a 440 pt hub); the hub closes so the window is not behind it.
    func openClipboardSettings() {
        openUnifiedSettings(destination: .settingsClipboard)
    }

    /// P1: the chip row's Library button — every clip, beyond the capped history the deck draws from (D3).
    func openLibrary() {
        openUnifiedSettings(destination: .clipboard)
    }

    // MARK: - D1: speak, edit

    private let speech = AVSpeechSynthesizer()
    var isSpeaking: Bool { speech.isSpeaking }

    /// D1 #36 — read a clip aloud with the system voice (on-device `AVSpeechSynthesizer`; the voice follows
    /// the text's dominant language when a matching voice is installed). Pressing again stops.
    func speak(_ record: ClipboardRecord) {
        guard !record.isLocked else { openLibraryForLocked(record); return }
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate); return }
        guard let text = NotchTextCache.fullText(snippet: record.textSnippet, payloadPath: record.payloadPath),
              !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        if let lang = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue,
           let voice = AVSpeechSynthesisVoice(language: lang) {
            utterance.voice = voice
        }
        speech.speak(utterance)
    }

    private var editorPanel: SurfacePanel?
    private let editorModel = NotchTextEditorModel()

    // MARK: - P9 — hand a session over to another agent

    private var handoffPanel: SurfacePanel?
    private let handoffModel = AgentHandoffModel()
    private var handoffSession: AgentSession?
    private var handoffDraft: AgentHandoffRunner.Draft?
    private var handoffTask: Task<Void, Never>?

    /// Read the session, show the message for the person to read / edit; nothing is sent until "Gửi".
    func beginHandoff(_ session: AgentSession, to target: AgentKind) {
        handoffSession = session
        handoffModel.source = session.agent
        handoffModel.sourceName = session.displayName
        handoffModel.noticeKey = nil
        handoffModel.sending = false
        handoffModel.onClose = { [weak self] in self?.endHandoff() }
        handoffModel.onSend = { [weak self] in self?.sendHandoff() }
        handoffModel.onRetarget = { [weak self] kind in
            self?.handoffModel.target = kind
            self?.handoffDraft?.target = kind
        }
        handoffModel.target = target
        handoffModel.loading = true
        handoffModel.text = ""
        if handoffPanel == nil {
            let p = SurfacePanel(kind: .interactive, size: CGSize(width: 600, height: 440))
            p.host(AgentHandoffView(model: handoffModel))
            handoffPanel = p
        }
        dismiss()
        handoffPanel?.show(anchor: .spotlight)
        handoffTask?.cancel()
        handoffTask = Task { [weak self] in
            let draft = await AgentHandoffRunner.shared.prepare(session, target: target)
            guard let self, !Task.isCancelled, self.handoffSession?.listID == session.listID else { return }
            var d = draft
            d.target = self.handoffModel.target       // the person may have picked another target while it read
            self.handoffDraft = d
            self.handoffModel.text = d.text
            self.handoffModel.turnCount = d.turnCount
            self.handoffModel.loading = false
        }
    }

    private func sendHandoff() {
        guard var d = handoffDraft, !handoffModel.sending else { return }
        d.text = handoffModel.text            // what the person edited is what goes
        d.target = handoffModel.target
        handoffModel.sending = true
        handoffModel.noticeKey = nil
        handoffTask = Task { [weak self] in
            let outcome = await AgentHandoffRunner.shared.send(d)
            guard let self else { return }
            self.handoffModel.sending = false
            switch outcome {
            case .started:
                self.endHandoff()
                self.present(LiveActivity.Item(kind: .agent, symbol: "arrow.triangle.branch", titleKey: "Đã chuyển phiên",
                                               detail: "\(d.source.displayName) → \(d.target.displayName)", tint: .good,
                                               duration: 4, buttons: [.openAgents]))
            case .copiedCommand:
                self.endHandoff()
                self.present(LiveActivity.Item(kind: .agent, symbol: "doc.on.clipboard", titleKey: "Đã chép lệnh mở Codex",
                                               detail: L10n.t("Dán vào terminal để bắt đầu."), tint: .good, duration: 5, buttons: []))
            case .failed(let key):
                self.handoffModel.noticeKey = key
            }
        }
    }

    func endHandoff() {
        handoffTask?.cancel(); handoffTask = nil
        handoffSession = nil
        handoffDraft = nil
        handoffPanel?.hide()
    }

    /// D1 #9 — open the clip's full text in the editor panel (built once, Spotlight position); "Sao chép"
    /// copies the edited text, which the monitor records as a new clip. The hub closes first.
    func editText(_ record: ClipboardRecord) {
        guard !record.isLocked else { openLibraryForLocked(record); return }
        editorModel.text = NotchTextCache.fullText(snippet: record.textSnippet, payloadPath: record.payloadPath) ?? ""
        editorModel.sourceType = record.type
        editorModel.onCopy = { [weak self] text in self?.copyText(text); self?.editorPanel?.hide() }
        editorModel.onClose = { [weak self] in self?.editorPanel?.hide() }
        if editorPanel == nil {
            let p = SurfacePanel(kind: .interactive, size: CGSize(width: 560, height: 380))
            p.host(NotchTextEditorView(model: editorModel))
            editorPanel = p
        }
        dismiss()
        editorPanel?.show(anchor: .spotlight)
        editorPanel?.installClickOutside { [weak self] in self?.editorPanel?.hide() }
    }

    /// Runs a transform on the record's FULL text (the snippet is a 200-character preview; long
    /// clips live in a payload file) and copies the result, which the monitor then records as a
    /// new clip. A transform that changes nothing says so instead of pretending.
    func applyTransform(_ t: ClipboardTransform, to record: ClipboardRecord) {
        let text = ClipboardText.fullText(snippet: record.textSnippet, payloadPath: record.payloadPath) ?? ""
        switch t.apply(to: text) {
        case .success(let out):
            let pb = NSPasteboard.general
            pb.clearContents(); pb.setString(out, forType: .string)
            ClipboardSounds.playCopy()
            model.clipboard.notice = "Đã sao chép kết quả."
        case .failure(let f):
            model.clipboard.notice = f.messageKey
        }
    }

    /// "Đi tới nguồn": bring the source app forward (always possible from a bundle id).
    func openSourceApp(bundleID: String) {
        AgentSessionMonitor.bringForward(bundleID: bundleID)   // activate(options:) is ignored from the notch (macOS 14+)
    }

    /// Build the panel ONCE — a hosting controller created on the way to the screen cost 0.15–0.65 s
    /// in QuitProtection. `sizingOptions = []` so SwiftUI never resizes the window to its content:
    /// the frame is owned by `NotchSurfaceLayout`, and the drawn shape animates inside it.
    private func prepare() {
        let p = SurfacePanel(kind: .notch, size: CGSize(width: 650, height: 228))
        p.sharingType = hideFromCapture ? .none : .readOnly          // B7; off by default since 2026-10-14 (owner could not screenshot it)
        // The surface is black in every state; system controls on it (menus, text-field placeholders,
        // selection colours) must think they are in Dark mode. Measured on the Light-appearance panel:
        // the search placeholder rendered (13,13,13) on (25,25,25) — 1.1:1 (review row 1).
        p.appearance = NSAppearance(named: .darkAqua)
        // A hosting VIEW subclass, not a controller: it must answer acceptsFirstMouse = true or every
        // control needs two clicks while another app is frontmost (the panel is never made key).
        let host = FirstMouseHostingView(rootView: NotchSurfaceView(model: model))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: p.frame.size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        panel = p
    }

    /// Size of the DRAWN shape for the rendered state (nil while nothing is drawn). N1: the window itself is
    /// bigger than the shape, so hit-tests and the drop target must use this, never `panel.frame`.
    private var drawnSize: CGSize?

    private func closeMirror() {
        model.mirrorController?.close()
        model.mirrorController = nil
    }

    private func synchronizeMirrorVisibility() {
        guard case .expanded = machine.state, machine.activeExtra == .mirror,
              panel?.isVisible == true, !isSystemSleeping else {
            closeMirror()
            return
        }
        if model.mirrorController == nil {
            let controller = MirrorCaptureController()
            controller.onAppear()
            model.mirrorController = controller
        }
    }

    private func hideSurface(_ panel: SurfacePanel) {
        if model.extraModule == .localChat {
            NotchLocalChatModel.shared.handleTabDisabled()
        }
        closeMirror()
        panel.hide()
        drawnSize = nil
    }

    /// The drawn shape in screen space: the view lays it out top-centred in the window, so it follows the
    /// window even after a pointer tray has been dragged aside by its title strip.
    private var drawnFrame: CGRect {
        guard let panel, panel.isVisible, let s = drawnSize else { return .zero }
        return CGRect(x: panel.frame.midX - s.width / 2, y: panel.frame.maxY - s.height, width: s.width, height: s.height)
    }

    /// N1 (2026-10-13, after measuring OneNotch 2.0.5: its notch window is ONE fixed 700×745 frame that did not
    /// move a pixel across 20 s of polling while the content animated inside it). The window now has ONE
    /// frame per anchor — `NotchSurfaceLayout.panelFrame` at the notch, the same size top-centred on the
    /// state's frame at the pointer — big enough for every state, so a state change never calls `setFrame`.
    /// The D0c grow / shrink-after-0.32 s / union dance is gone with it. The transparent remainder of the
    /// window passes clicks through (measured with `NSWindow.windowNumber(at:)` before this shipped).
    private func render() {
        guard let panel else { return }
        guard enabled, !isSystemSleeping, !isPastingFromNotch else { hideSurface(panel); return }
        guard let screen = resolveSurfaceScreen(busy: surfaceIsBusy) else {
            hideSurface(panel)
            return
        }
        // Keep a live NSScreen reference for the open session. If it disconnects, the resolver
        // returns a connected fallback and this reference is refreshed without discarding page/task state.
        surfaceScreen = screen
        if shouldHideForFullscreen(on: screen) {
            hideSurface(panel)
            return
        }
        let notch = Self.notch(on: screen)

        let settingsPresented = machine.activeExtra == .settings
        let scale = Self.displayID(for: screen).map { displayScale(for: $0) } ?? .regular
        var metrics = NotchSurfaceLayout.Metrics.standard.resized(scale)
        let topClearance: CGFloat = (notch.height > 0) ? max(notch.height, metrics.bandHeight) : metrics.plainHeaderHeight
        metrics.settingsBodyHeight = NotchSurfaceLayout.clampedSettingsBodyHeight(
            screenHeight: screen.frame.height,
            visibleHeight: screen.visibleFrame.height,
            topClearance: topClearance,
            metrics: metrics
        )
        metrics.settingsWidth = min(metrics.settingsWidth, max(metrics.wideWidth, screen.frame.width - 2 * metrics.topFillet - 24))
        model.displayScale = scale
        model.settingsBodyHeight = metrics.settingsBodyHeight
        model.settingsWidth = metrics.settingsWidth
        syncPanelLevelForModals()
        let layoutState: NotchSurfaceMachine.State = {
            if case .expanded = machine.state, model.extraModule != nil {
                return model.preferNarrowExtraModule && !settingsPresented ? .expanded(.nowPlaying) : .expanded(.aiUsage)
            }
            return machine.state
        }()
        let useCollapsedProjection = (machine.state == .collapsed)
        let wingProj: NotchCollapsedSignal.WingProjection? = useCollapsedProjection ? collapsedProjection : nil
        guard let target = NotchSurfaceLayout.frame(for: layoutState, anchor: machine.anchor,
                                                    itemCount: wingProj?.itemCount ?? machine.itemCount,
                                                    notch: notch,
                                                    screen: screen.frame, visible: screen.visibleFrame,
                                                    pointer: shakePoint,
                                                    timerActive: wingProj?.timerActive ?? clockSuite.hasAnyActiveClock,
                                                    nowPlayingActive: wingProj?.nowPlayingActive ?? NowPlayingMonitor.shared.hasTrack,
                                                    agentActive: wingProj?.agentActive ?? model.agentActive,
                                                    agentBusy: wingProj?.agentBusy ?? model.agentBusy,
                                                    agentCount: wingProj?.agentCount ?? model.agentCount,
                                                    agentKindCount: wingProj?.agentKindCount ?? model.agentKindCount,
                                                    pillOnPlainScreens: pillOnPlainScreens,
                                                    compactActivity: model.activity?.kind.isKeyFeedback == true,
                                                    settingsPresented: settingsPresented, metrics: metrics) else {
            model.state = .collapsed
            model.itemCount = machine.itemCount
            hideSurface(panel)
            renderedAnchor = .notch
            return
        }
        drawnSize = target.size
        let wasVisible = panel.isVisible
        let anchorChanged = machine.anchor != renderedAnchor
        let displayID = Self.displayID(for: screen)
        let displayChanged = renderedDisplayID != displayID
        renderedDisplayID = displayID
        renderedAnchor = machine.anchor
        panel.hasShadow = machine.anchor == .pointer      // at the notch a shadow would reveal the rect

        let fixed: CGRect
        switch machine.anchor {
        case .notch:
            fixed = NotchSurfaceLayout.panelFrame(notch: notch, screen: screen.frame, settingsPresented: settingsPresented, metrics: metrics)
        case .pointer:
            // A tray at the pointer may have been dragged aside by its title strip: while it stays visible at
            // the pointer, every update (a file added, a page change) keeps it where the user put it.
            let size = NotchSurfaceLayout.panelSize(notch: notch, settingsPresented: settingsPresented, metrics: metrics)
            if wasVisible && !anchorChanged {
                if panel.frame.size != size || displayChanged || !screen.visibleFrame.intersects(panel.frame) {
                    let resized = CGRect(x: panel.frame.midX - size.width / 2, y: panel.frame.maxY - size.height,
                                         width: size.width, height: size.height)
                    fixed = SurfaceGeometry.clamp(resized, into: screen.visibleFrame)
                } else {
                    fixed = panel.frame
                }
            } else {
                fixed = SurfaceGeometry.clamp(CGRect(x: target.midX - size.width / 2, y: target.maxY - size.height,
                                                     width: size.width, height: size.height), into: screen.visibleFrame)
            }
        }
        if panel.frame != fixed { panel.setFrame(fixed, display: true) }   // first show, anchor change or screen change only

        if !wasVisible || anchorChanged {
            // D0c: at the notch the surface GROWS OUT OF THE NOTCH — the shape starts at the notch's own size and
            // springs to the state's size on the next run-loop turn. At the pointer (a shake) it appears at once.
            let grow = NotchMotionPolicy.shouldGrowFromNotch(
                wasVisible: wasVisible,
                anchor: machine.anchor,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                model.appearFromNotch = grow
                applyModel(notch: notch)
            }
            if !wasVisible { panel.orderFrontRegardless() }   // never key: the user's app keeps focus
            synchronizeMirrorVisibility()
            if grow {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.model.appearFromNotch = false }
                }
            }
            return
        }
        applyModel(notch: notch)
        synchronizeMirrorVisibility()
    }

    private func shouldHideForFullscreen(on screen: NSScreen) -> Bool {
        let policy = NotchFullscreenVisibility.parse(fullscreenVisibilityRaw)
        guard policy != .show else { return false }
        let expanded: Bool = { if case .expanded = machine.state { return true }; return false }()
        let mustRemainVisible = NotchFullscreenRules.mustRemainVisible(
            expanded: expanded, taskRunning: machine.taskRunning, agentsNeedingYou: model.agentsNeedingYou,
            replyPending: model.agentReplyTarget != nil, composerOpen: model.newWindowlessOpen,
            activityHasButtons: !(model.activity?.buttons.isEmpty ?? true))
        guard !mustRemainVisible else { return false }
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return false
        }
        let displayID = displayNumber.uint32Value
        let inspection: FullscreenInspection
        if let cached = fullscreenInspections[displayID], cached.frontmostPID == frontmostPID {
            inspection = cached
        } else {
            inspection = inspectFullscreenWindow(on: displayID, topInset: screen.safeAreaInsets.top,
                                                 frontmostPID: frontmostPID)
            fullscreenInspections[displayID] = inspection
        }
        let snapshot = NowPlayingMonitor.shared.liveSnapshot
        return NotchFullscreenRules.shouldHide(policy, context: .init(
            fullscreenOwnerPID: inspection.fullscreenOwnerPID,
            frontmostPID: inspection.frontmostPID,
            mediaPID: snapshot?.pid,
            mediaPlaying: snapshot?.playing == true,
            mustRemainVisible: mustRemainVisible
        ))
    }

    /// `AXFullScreen` of the frontmost app's focused window; nil when Accessibility is not granted or the app
    /// does not answer within 0.25 s (a hung app must not stall the notch). Read at most once per inspection.
    private func frontmostAXFullScreen(pid: Int32) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, "AXFullScreen" as CFString, &value) == .success else {
            return nil
        }
        return value as? Bool
    }

    private func inspectFullscreenWindow(on displayID: UInt32, topInset: CGFloat, frontmostPID: Int32?) -> FullscreenInspection {
        guard let frontmostPID,
              let displayWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return FullscreenInspection(frontmostPID: frontmostPID, fullscreenOwnerPID: nil) }

        let displayBounds = CGDisplayBounds(displayID)
        guard displayBounds.width > 0, displayBounds.height > 0 else {
            return FullscreenInspection(frontmostPID: frontmostPID, fullscreenOwnerPID: nil)
        }
        var axFullScreen: Bool??   // read lazily: only a below-housing candidate needs it
        for window in displayWindows {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32, pid == frontmostPID,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            if NotchFullscreenRules.matchesDisplayFrame(frame, displayBounds) {
                return FullscreenInspection(frontmostPID: frontmostPID, fullscreenOwnerPID: pid)
            }
            guard NotchFullscreenRules.isFullscreenFrame(frame, display: displayBounds, topInset: topInset,
                                                         axFullScreen: true) else { continue }
            if axFullScreen == nil { axFullScreen = .some(frontmostAXFullScreen(pid: pid)) }
            if NotchFullscreenRules.isFullscreenFrame(frame, display: displayBounds, topInset: topInset,
                                                      axFullScreen: axFullScreen ?? nil) {
                return FullscreenInspection(frontmostPID: frontmostPID, fullscreenOwnerPID: pid)
            }
        }
        return FullscreenInspection(frontmostPID: frontmostPID, fullscreenOwnerPID: nil)
    }

    private func applyModel(notch: CGRect) {
        model.notchSize = notch.size
        model.anchor = machine.anchor
        model.itemCount = machine.itemCount
        model.state = machine.state
    }

    // MARK: - Live activities (B4)

    private var activityQueue = LiveActivity.Queue()
    private var activityWork: DispatchWorkItem?

    /// True when a notice can actually be drawn (the surface exists and is on). Callers with a
    /// fallback (AlertMonitor's banner) check this first.
    var canPresentActivities: Bool { enabled && panel != nil }

    /// Volume / brightness feedback can be drawn right now: everywhere but the open hub. The key interceptor swallows
    /// a key only when this is true, so inside the hub the key reaches macOS and its own square answers.
    var canShowKeyFeedback: Bool {
        guard canPresentActivities else { return false }
        if case .expanded = machine.state { return false }
        return true
    }

    func present(_ item: LiveActivity.Item) {
        guard canPresentActivities else { return }
        // A level that could not be drawn now would surface later as stale news (the CoreAudio path reports changes
        // made inside the hub, where the key went to macOS).
        if item.kind.isKeyFeedback, !canShowKeyFeedback { return }
        let previousMessage = activityQueue.localMessageID
        let changed = activityQueue.push(item)
        if let previousMessage, activityQueue.localMessageID != previousMessage {
            NotchMessageModel.shared.notifyDismissed(id: previousMessage)
        }
        if changed { showCurrentActivity() }
    }

    private func showLocalMessage(_ payload: NotchMessageRules.NoticePayload) {
        guard canPresentActivities else {
            NotchMessageModel.shared.notifyDismissed(id: payload.id)
            return
        }
        present(LiveActivity.Item(
            kind: .localMessage,
            symbol: "bubble.left",
            titleKey: "Tin nhắn cục bộ",
            detail: payload.text,
            tint: .neutral,
            duration: payload.duration,
            localMessageID: payload.id
        ))
        // The notice waits behind the expanded editor until the Island is collapsed.
        dismiss()
    }

    private func dismissLocalMessage(id: UUID) {
        if activityQueue.current?.localMessageID == id {
            activityWork?.cancel()
            activityTimeUp()
        } else {
            activityQueue.removePendingLocalMessage(id: id)
        }
    }

    private func showCurrentActivity() {
        activityWork?.cancel(); activityWork = nil
        guard let item = activityQueue.current else { return }
        // A notice that cannot be drawn now (hub open, peek) waits in line instead of timing out unseen; `dispatch`
        // resumes it when the notch is idle again.
        guard machine.state.isIdle || item.kind.isKeyFeedback else {
            activityQueue.hold(); model.activity = nil
            return
        }
        model.activity = item
        if machine.state == .activity { render() }
        else if item.kind.isKeyFeedback { dispatch(.feedbackShown) }
        else { dispatch(.activityShown) }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.activityTimeUp() } }
        activityWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + item.duration, execute: work)
    }

    /// §3b #33 — a button on the notice was pressed: end the notice at once, then do what it says.
    func pressActivityButton(_ b: LiveActivity.Button) {
        activityWork?.cancel(); activityWork = nil
        activityTimeUp()
        switch b {
        case .join(let url): NSWorkspace.shared.open(url)
        case .snooze(let key): CalendarGlanceMonitor.shared.snooze(key: key)
        case .openCalendar: reveal(page: .calendar)
        case .openAgents: reveal(page: .agents)
        case .handOff(let listID, let target):
            // Opens the same preview as the row's "Chuyển sang…" menu — the person still reads it and presses Send.
            if let s = AgentSessionMonitor.shared.sessions.first(where: { $0.listID == listID }) { beginHandoff(s, to: target) }
            else { reveal(page: .agents) }
        case .hydrateAck:
            acknowledgeHydration()
        case .hydrateSnooze(let minutes):
            snoozeHydration(minutes: minutes)
        case .revealFile(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .stopDeviceRing:
            DeviceHubController.shared.stopLocalRing(reason: 1)
        case .copyOTP(let code):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        case .mutePhoneCall(let peerID, let callID):
            DeviceHubController.shared.muteIncomingPhoneCall(peerID: peerID, callID: callID)
        }
    }

    private func activityTimeUp() {
        activityWork = nil
        if let id = activityQueue.current?.localMessageID {
            NotchMessageModel.shared.notifyDismissed(id: id)
        }
        if activityQueue.advance() != nil {
            showCurrentActivity()
        } else {
            model.activity = nil
            dispatch(.activityEnded)
            // The peek came back: the leave clock restarts now (a pointer that left during the level gets the full grace
            // from this moment), and one tick decides instead of waiting for the next mouse move.
            if machine.state == .peek {
                leftAt = nil; graceWork?.cancel(); graceWork = nil
                tick()
            }
        }
    }

    // MARK: - Countdown, Stopwatch, Pomodoro & Hydration (B4b + XF-ISLAND 1B)

    private var clockSuite = NotchClockSuite()
    private var countdownTicker: Timer?
    private var hydrationWork: DispatchWorkItem?
    private var terminateObserver: NSObjectProtocol?
    private var didRestoreClockState = false

    private var countdown: LiveActivity.Countdown? {
        get { clockSuite.countdown }
        set { clockSuite.countdown = newValue }
    }

    var timerRunning: Bool { countdown != nil }

    /// P2: the idle stepper's minutes (`notch.timer.minutes`, ONE reader here; the page writes through `setTimerDraft`).
    static let timerDraftKey = "notch.timer.minutes"
    var timerDraftMinutes: Int {
        LiveActivity.validTimerMinutes(UserDefaults.standard.object(forKey: Self.timerDraftKey) as? Int ?? LiveActivity.timerDefaultMinutes)
    }

    func setTimerDraft(minutes: Int) {
        let m = LiveActivity.validTimerMinutes(minutes)
        UserDefaults.standard.set(m, forKey: Self.timerDraftKey)
        model.timerDraftMinutes = m
    }

    func selectClockMode(_ mode: NotchClockMode) {
        guard clockSuite.selectedMode != mode else { return }
        clockSuite.selectedMode = mode
        persistClockState()
        let hadBadge = model.timerText != nil
        syncClockModel(at: Date())
        if hadBadge != (model.timerText != nil) || model.timerText != nil { render() }
    }

    /// A 1 s ticker exists ONLY while a clock RUNS (countdown, stopwatch, or pomodoro); none while paused or idle.
    func startTimer(minutes: Int) {
        guard enabled, panel != nil else { return }
        let now = Date()
        clockSuite.selectedMode = .countdown
        clockSuite.countdown = LiveActivity.Countdown(minutes: minutes, now: now)
        commitClockChange(at: now, forceRender: true)
    }

    /// P2: freeze / restart the clock. A paused countdown keeps its wing (the time left, with a pause glyph) and no ticker.
    func pauseTimer() {
        guard let c = countdown, !c.isPaused else { return }
        let now = Date()
        clockSuite.countdown = c.paused(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func resumeTimer() {
        guard let c = countdown, c.isPaused else { return }
        let now = Date()
        clockSuite.countdown = c.resumed(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    /// P2: "−5 / +5" on a running or paused countdown (what is left stays within 1 minute … the maximum).
    func extendTimer(byMinutes minutes: Int) {
        guard let c = countdown else { return }
        let now = Date()
        clockSuite.countdown = c.extended(byMinutes: minutes, now: now)
        commitClockChange(at: now, forceRender: false)
    }

    func cancelTimer() {
        let now = Date()
        clockSuite.countdown = nil
        commitClockChange(at: now, forceRender: true)
    }

    // MARK: - Stopwatch

    func startStopwatch() {
        guard enabled, panel != nil else { return }
        let now = Date()
        clockSuite.selectedMode = .stopwatch
        clockSuite.stopwatch = clockSuite.stopwatch.started(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func pauseStopwatch() {
        guard clockSuite.stopwatch.isRunning else { return }
        let now = Date()
        clockSuite.stopwatch = clockSuite.stopwatch.paused(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func resumeStopwatch() {
        guard enabled, panel != nil, clockSuite.stopwatch.isPaused else { return }
        let now = Date()
        clockSuite.stopwatch = clockSuite.stopwatch.resumed(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func lapStopwatch() {
        guard clockSuite.stopwatch.isActive else { return }
        let now = Date()
        clockSuite.stopwatch = clockSuite.stopwatch.recordedLap(at: now)
        commitClockChange(at: now, forceRender: false)
    }

    func resetStopwatch() {
        let now = Date()
        clockSuite.stopwatch = clockSuite.stopwatch.reset()
        commitClockChange(at: now, forceRender: true)
    }

    // MARK: - Pomodoro

    func startPomodoro() {
        guard enabled, panel != nil else { return }
        let now = Date()
        clockSuite.selectedMode = .pomodoro
        clockSuite.pomodoro = clockSuite.pomodoro.started(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func pausePomodoro() {
        guard clockSuite.pomodoro.isRunning else { return }
        let now = Date()
        clockSuite.pomodoro = clockSuite.pomodoro.paused(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func resumePomodoro() {
        guard enabled, panel != nil, clockSuite.pomodoro.isPaused else { return }
        let now = Date()
        clockSuite.pomodoro = clockSuite.pomodoro.resumed(at: now)
        commitClockChange(at: now, forceRender: true)
    }

    func skipPomodoroPhase() {
        let now = Date()
        clockSuite.pomodoro = clockSuite.pomodoro.skipped()
        commitClockChange(at: now, forceRender: true)
    }

    func resetPomodoro() {
        let now = Date()
        clockSuite.pomodoro = clockSuite.pomodoro.reset()
        commitClockChange(at: now, forceRender: true)
    }

    // MARK: - Hydration reminder (optional, independent switch)

    func setHydrationEnabled(_ isOn: Bool) {
        let now = Date()
        clockSuite.hydration.setEnabled(isOn, now: now)
        commitClockChange(at: now, forceRender: false)
    }

    func setHydrationInterval(minutes: Int) {
        let now = Date()
        clockSuite.hydration.setInterval(minutes: minutes, now: now)
        commitClockChange(at: now, forceRender: false)
    }

    func setHydrationDailyLimit(_ limit: Int) {
        let now = Date()
        clockSuite.hydration.setDailyLimit(limit, now: now)
        commitClockChange(at: now, forceRender: false)
    }

    func acknowledgeHydration() {
        let now = Date()
        clockSuite.hydration.acknowledge(now: now)
        commitClockChange(at: now, forceRender: false)
    }

    func snoozeHydration(minutes: Int = NotchHydrationReminder.snoozeMinutes) {
        let now = Date()
        clockSuite.hydration.snooze(minutes: minutes, now: now)
        commitClockChange(at: now, forceRender: false)
    }

    // MARK: - Clock persistence, sleep/wake & single ticker

    private func persistClockState() {
        let defaults = UserDefaults.standard
        if let data = clockSuite.encoded() {
            defaults.set(data, forKey: NotchClockSuite.stateStorageKey)
        }
        defaults.set(clockSuite.hydration.enabled, forKey: NotchHydrationReminder.enabledKey)
        defaults.set(clockSuite.hydration.intervalMinutes, forKey: NotchHydrationReminder.intervalKey)
    }

    private func restoreClockStateIfNeeded() {
        guard !didRestoreClockState else { return }
        didRestoreClockState = true
        let defaults = UserDefaults.standard
        let now = Date()
        let savedData = defaults.data(forKey: NotchClockSuite.stateStorageKey)
        let hydrationEnabled = defaults.object(forKey: NotchHydrationReminder.enabledKey) as? Bool
        let hydrationInterval = defaults.object(forKey: NotchHydrationReminder.intervalKey) as? Int
        clockSuite = NotchClockSuite.decoded(
            from: savedData,
            hydrationEnabledOverride: hydrationEnabled,
            hydrationIntervalOverride: hydrationInterval,
            now: now
        )
        reconcileClockSuite(at: now, forceRender: true)
    }

    private func handleSystemWake() {
        guard enabled else { return }
        reconcileClockSuite(at: Date(), forceRender: true)
    }

    private func commitClockChange(at now: Date, forceRender: Bool) {
        persistClockState()
        updateClockSchedulers(at: now)
        let hadBadge = model.timerText != nil
        let hadPaused = model.timerBadgePaused
        syncClockModel(at: now)
        if forceRender || hadBadge != (model.timerText != nil) || hadPaused != model.timerBadgePaused {
            render()
        }
    }

    private func updateClockSchedulers(at now: Date) {
        if clockSuite.needsSecondTicker {
            if countdownTicker == nil {
                let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.tickCountdown() }
                }
                RunLoop.main.add(t, forMode: .common)
                countdownTicker = t
            }
        } else {
            countdownTicker?.invalidate()
            countdownTicker = nil
        }

        hydrationWork?.cancel()
        hydrationWork = nil
        if enabled, let seconds = clockSuite.hydration.secondsUntilDue(at: now) {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.reconcileClockSuite(at: Date(), forceRender: false) }
            }
            hydrationWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, seconds), execute: work)
        }
    }

    private func syncClockModel(at now: Date) {
        model.clockMode = clockSuite.selectedMode
        model.timer = clockSuite.countdown
        model.stopwatch = clockSuite.stopwatch
        model.pomodoro = clockSuite.pomodoro
        model.hydration = clockSuite.hydration
        model.timerNow = now
        if let badge = clockSuite.collapsedBadge(at: now),
           !(model.isTimerDetached && badge.mode == .pomodoro && badge.isPaused) {
            model.timerText = badge.text
            model.timerBadgeMode = badge.mode
            model.timerBadgeSymbol = badge.symbol
            model.timerBadgePaused = badge.isPaused
        } else {
            model.timerText = nil
            model.timerBadgeMode = .countdown
            model.timerBadgeSymbol = "timer"
            model.timerBadgePaused = false
        }
    }

    private func reconcileClockSuite(at now: Date, forceRender: Bool) {
        let events = clockSuite.reconcile(at: now)
        if !events.isEmpty {
            persistClockState()
        }
        updateClockSchedulers(at: now)
        let hadBadge = model.timerText != nil
        let hadPaused = model.timerBadgePaused
        syncClockModel(at: now)
        if forceRender || !events.isEmpty || hadBadge != (model.timerText != nil) || hadPaused != model.timerBadgePaused {
            render()
        }
        for event in events {
            switch event {
            case .countdownFinished(let c):
                NSSound(named: "Glass")?.play()
                present(LiveActivity.timerFinishedItem(c))
            case .pomodoroPhaseFinished(let completed, let next, _):
                NSSound(named: "Glass")?.play()
                present(NotchClockSuite.pomodoroFinishedItem(completed: completed, next: next))
            case .hydrationDue(let intervalMinutes):
                NSSound(named: "Pop")?.play()
                present(NotchClockSuite.hydrationDueItem(intervalMinutes: intervalMinutes))
            }
        }
    }

    private func tickCountdown() {
        reconcileClockSuite(at: Date(), forceRender: false)
    }

    // MARK: - Hub actions (B2d)

    private var job: Task<Void, Never>?

    /// Runs one action on the held (or selected) files. One job at a time; progress is counted in files done.
    func run(_ action: NotchActions.Action) {
        guard model.task?.isRunning != true, model.task?.isAwaitingReview != true else { return }
        DropTrayStore.shared.refreshStatuses()
        let resolved = DropTrayActionResolution.resolve(
            items: DropTrayStore.shared.items,
            selection: model.traySelection,
            id: \.id,
            isActionable: \.status.isActionable
        )
        let items = resolved.targets.map { URL(fileURLWithPath: $0.path) }
        guard !items.isEmpty else {
            model.notice = "Không có tệp hợp lệ để thao tác."
            return
        }
        model.notice = nil
        if action == .airDrop { airDropFileURLs(items); return }
        let inputs = NotchActions.inputs(for: action, from: items)
        guard !inputs.isEmpty else { return }
        if case .convert = action { prepareImageReview(action, inputs: inputs); return }
        if case .resize = action { prepareImageReview(action, inputs: inputs); return }
        model.task = NotchTask(action: action, total: NotchActions.stepCount(for: action, inputs: inputs.count))
        model.ocrSummary = nil
        dispatch(.taskStarted)
        job = Task { [weak self] in
            await self?.execute(action, inputs: inputs)
            self?.finishJob()
        }
    }

    private func prepareImageReview(_ action: NotchActions.Action, inputs: [URL]) {
        model.task = NotchTask(action: action, total: inputs.count, awaitingImageReview: true)
        model.ocrSummary = nil
        dispatch(.taskStarted)
        job = Task { [weak self] in
            let rows = await Task.detached(priority: .utility) { () -> [NotchTask.ImageReviewRow] in
                inputs.map { url in
                    let options: ImageRunner.TransformOptions
                    switch action {
                    case .convert(let target): options = .init(format: target, outputOperation: .convert(target))
                    case .resize(let pixels):
                        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                              let uti = CGImageSourceGetType(source) as String?,
                              let format = ImageEngine.Target.allCases.first(where: { $0.uti == uti }) else {
                            return .init(url: url, preview: nil, options: nil, failure: .noEncoder(url.pathExtension.uppercased()))
                        }
                        options = .init(target: .longestEdge(pixels), format: format, outputOperation: .resize(maxPixels: pixels))
                    default:
                        return .init(url: url, preview: nil, options: nil, failure: .invalidTransform(url.lastPathComponent))
                    }
                    switch ImageRunner.preview(url, options: options) {
                    case .success(let preview): return .init(url: url, preview: preview, options: options, failure: nil)
                    case .failure(let failure): return .init(url: url, preview: nil, options: options, failure: failure)
                    }
                }
            }.value
            guard let self, !Task.isCancelled, self.model.task?.isAwaitingReview == true else { return }
            self.model.task?.setReviewRows(rows)
            self.job = nil
        }
    }

    func confirmImageReview() {
        guard let rows = model.task?.imageReviewRows, model.task?.isAwaitingReview == true else { return }
        model.task?.beginReviewedWork()
        job = Task { [weak self] in
            guard let self else { return }
            for row in rows {
                if Task.isCancelled || self.model.task?.isRunning != true { break }
                guard let preview = row.preview, let options = row.options, !preview.willSkip else {
                    let failure = row.failure ?? .invalidTransform("Ảnh nhỏ hơn kích thước đích; sẽ bỏ qua nếu không bật phóng lớn.")
                    self.model.task?.stepFailed(key: failure.messageKey, detail: failure.detail)
                    continue
                }
                let result = await Task.detached(priority: .userInitiated) {
                    ImageRunner.transform(row.url, options: options, expectedIdentity: preview.identity)
                }.value
                switch result {
                case .success(let output): self.model.task?.stepSucceeded(output: output)
                case .failure(let failure): self.model.task?.stepFailed(key: failure.messageKey, detail: failure.detail)
                }
            }
            self.finishJob()
        }
    }

    func cancelTask() {
        job?.cancel()                       // ArchiveRunner terminates its child; per-file loops stop
        model.task?.cancel()
        dispatch(.taskEnded)
    }

    func revealResults() {
        guard let outs = model.task?.outputs, !outs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(outs)
    }

    private func execute(_ action: NotchActions.Action, inputs: [URL]) async {
        let exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
        switch action {
        case .zip:
            let base = inputs[0].deletingLastPathComponent().appendingPathComponent("XFinder.zip")
            guard case .write(let out) = ArchiveEngine.destination(base: base, policy: .keepBoth, exists: exists) else { return }
            switch await ArchiveRunner.compress(sources: inputs, format: .zip, output: out) {
            case .success(let url): model.task?.stepSucceeded(output: url)
            case .failure(let f):
                DiagnosticsLog.record("archive", "notchZip." + f.diagnosticCode)
                model.task?.stepFailed(key: f.messageKey, detail: f.detail ?? "")
            }
        case .mergePDFs:
            let folder = inputs[0].deletingLastPathComponent()
            switch await Task.detached(priority: .userInitiated, operation: { PdfRunner.merge(inputs, into: folder) }).value {
            case .success(let o): model.task?.stepSucceeded(output: o.url)
            case .failure(let f): model.task?.stepFailed(key: f.messageKey, detail: f.detail)
            }
        case .convert, .removeBackground:
            for url in inputs {
                if Task.isCancelled || model.task?.isRunning != true { break }
                let r = await Task.detached(priority: .userInitiated, operation: { () -> Result<URL, ImageRunner.Failure> in
                    if case .convert(let t) = action { return ImageRunner.convert(url, to: t) }
                    return ImageRunner.removeBackground(url)
                }).value
                switch r {
                case .success(let out): model.task?.stepSucceeded(output: out)
                case .failure(let f): model.task?.stepFailed(key: f.messageKey, detail: f.detail)
                }
            }
        case .toPDF:
            switch await Task.detached(priority: .userInitiated, operation: { PDFAssembler.assemble(inputs) }).value {
            case .success(let out): model.task?.stepSucceeded(output: out)
            case .failure(let f): model.task?.stepFailed(key: f.messageKey, detail: f.detail)
            }
        case .resize(let px):
            for url in inputs {
                if Task.isCancelled || model.task?.isRunning != true { break }
                switch await Task.detached(priority: .userInitiated, operation: { ImageRunner.resize(url, maxPixels: px) }).value {
                case .success(let out): model.task?.stepSucceeded(output: out)
                case .failure(let f): model.task?.stepFailed(key: f.messageKey, detail: f.detail)
                }
            }
        case .ocr:
            // Each image's text goes beside it as .txt; all of it, in order, goes on the clipboard (the monitor
            // records it as a clip). The summary line carries the one number that is measured: characters.
            var texts: [String] = []
            for url in inputs {
                if Task.isCancelled || model.task?.isRunning != true { break }
                switch await Task.detached(priority: .userInitiated, operation: { ImageTextOCR.recognize(url) }).value {
                case .success(let text):
                    let out = ImageTextOCR.outputURL(for: url, exists: exists)
                    do { try text.write(to: out, atomically: true, encoding: .utf8); texts.append(text); model.task?.stepSucceeded(output: out) }
                    catch { model.task?.stepFailed(key: "Không ghi được: ", detail: out.lastPathComponent) }
                case .failure(let f): model.task?.stepFailed(key: f.messageKey, detail: f.detail)
                }
            }
            if !texts.isEmpty {
                let all = texts.joined(separator: "\n\n")
                let pb = NSPasteboard.general; pb.clearContents(); pb.setString(all, forType: .string)
                model.ocrSummary = "\(L10n.t("Đã nhận dạng "))\(all.count)\(L10n.t(" ký tự, đã sao chép và lưu .txt cạnh ảnh."))"
            }
        case .airDrop:
            break
        }
    }

    private func finishJob() {
        job = nil
        if let t = model.task, !t.outputs.isEmpty {
            ActionHistoryStore.shared.record(kind: Self.historyKind(t.action),
                                             summary: "\(L10n.t("Từ notch: "))\(t.outputs.count)\(L10n.t(" tệp kết quả"))",
                                             detail: t.outputs.map(\.path).joined(separator: "\n"))
        }
        dispatch(.taskEnded)
    }

    private static func historyKind(_ a: NotchActions.Action) -> String {
        switch a {
        case .zip: return "compress"
        case .mergePDFs: return "pdf"
        case .convert, .removeBackground, .resize: return "image"
        case .toPDF: return "pdf"
        case .ocr, .airDrop: return "other"
        }
    }

    // MARK: - Detail window (grid of every staged file)

    func toggleDetail() {
        if let d = detailPanel, d.isVisible {
            d.orderOut(nil)
        } else {
            showDetailPanel()
        }
    }

    private func showDetailPanel() {
        if detailPanel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
            p.title = L10n.t("Khay thả")
            p.contentView = NSHostingView(rootView: DropTrayDetailGrid())
            p.isReleasedWhenClosed = false
            detailPanel = p
        }
        detailPanel?.center()
        detailPanel?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Transparent Notch Drop Sensor (Finder Desktop Drag Support)

    private func armDragSensor(on screen: NSScreen, notch: CGRect) {
        let zone = NotchSurfaceLayout.dragZone(notch: notch, screen: screen.frame)
        let sensor: NSPanel
        if let existing = dragSensorPanel {
            sensor = existing
        } else {
            let p = NSPanel(
                contentRect: zone,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.animationBehavior = .none
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let view = NotchDragSensorView(frame: NSRect(origin: .zero, size: zone.size))
            view.autoresizingMask = [.width, .height]
            view.onFileDragEntered = { [weak self] in
                self?.handleFileDragEnteredSensor()
            }
            p.contentView = view
            dragSensorPanel = p
            sensor = p
        }
        if sensor.frame != zone {
            sensor.setFrame(zone, display: false)
        }
        if !sensor.isVisible {
            sensor.orderFrontRegardless()
        }
    }

    private func hideDragSensor() {
        dragSensorPanel?.orderOut(nil)
    }

    private func handleFileDragEnteredSensor() {
        hideDragSensor()
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? WindowManager.screenUnderPointer()
        guard settings.dragIntoNotchOpens, pointerScreenCanOpenSurface(screen) else { return }
        if !state.isOpen {
            surfaceScreen = resolveSurfaceScreen(pointerScreen: screen, busy: false) ?? screen
        }
        dispatch(.fileDragInZone)
    }
}

/// Imperceptible `NSDraggingDestination` strip ordered front over the Notch drag zone ONLY
/// while a left-mouse drag is active and the Island is collapsed. Ensures Finder Desktop icon
/// drags (which otherwise stay internal to the Desktop and don't bump `NSPasteboard(name: .drag)`
/// until hitting a drop-enabled window) trigger `draggingEntered(_:)` and open the Drop Tray.
@MainActor
private final class NotchDragSensorView: NSView {
    var onFileDragEntered: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([
            .fileURL,
            .URL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            NSPasteboard.PasteboardType("com.apple.finder.node"),
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        // Minimal non-zero alpha so WindowServer delivers draggingEntered(_:) to this panel.
        NSColor.black.withAlphaComponent(0.004).setFill()
        dirtyRect.fill()
    }

    private static func pasteboardHasFiles(_ pb: NSPasteboard) -> Bool {
        let types = Set((pb.types ?? []).map(\.rawValue))
        if types.contains("public.file-url")
            || types.contains("NSFilenamesPboardType")
            || types.contains("com.apple.finder.node")
            || types.contains("com.apple.pasteboard.promised-file-url") {
            return true
        }
        return pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard Self.pasteboardHasFiles(sender.draggingPasteboard) else { return [] }
        onFileDragEntered?()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard Self.pasteboardHasFiles(sender.draggingPasteboard) else { return [] }
        return .copy
    }
}

/// Root SwiftUI host for the detached `FloatingTimerPanel` — shares the live `@Observable` `NotchSurfaceModel`
/// so Play/Pause/Reset/Theme changes stay 100% synchronized in 0 ms with the collapsed pill and Notch.
private struct DetachedFocusTimerHost: View {
    var model: NotchSurfaceModel
    var onRedock: () -> Void

    var body: some View {
        FocusTimerCardView(
            model: model,
            theme: model.timerTheme,
            isDetachedWindow: true,
            onDetach: nil,
            onRedock: onRedock
        )
        .frame(width: 194, height: 208)
        .padding(1)
    }
}
