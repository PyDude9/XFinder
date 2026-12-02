import AppKit
import Quartz
import UniformTypeIdentifiers

/// XF-T30 W7 — the Preview pane toggle (⇧⌘P) and the slideshow (⌥⌘Y). Contract docs/specs/XF-T30-w78-contract.md.
/// W7 builder (model). Deliberately independent of `BrowserWindowController`'s own `toggleQuickLook` (Space/⌘Y):
/// the spec calls out "Space/⌘Y unaffected" — the slideshow panel is driven by its own tiny data source here
/// rather than reusing that controller's private one (not a file this builder owns, per contract §6).
extension BrowserWindowModel {
    func performPreviewCommand(_ command: BrowserCommand) -> Bool {
        switch command {
        case .togglePreview:
            UserDefaults.standard.set(!BrowserSettings.showPreview, forKey: "fileBrowser.showPreview")
            return true
        case .slideshow:
            return PreviewSlideshow.shared.start(for: active)
        default:
            return false
        }
    }

    func canPerformPreviewCommand(_ command: BrowserCommand) -> Bool {
        switch command {
        case .togglePreview:
            return true
        case .slideshow:
            guard !ArchiveTreeRules.isArchiveVirtualPath(active.path) else { return false }
            return !PreviewSlideshow.items(for: active).isEmpty
        default:
            return false
        }
    }

    /// XF-T42-W5a: Space (`quickLook`) on a selected entry inside an archive lazily extracts **only that single file**
    /// into the tab's bounded temporary preview cache (`NSTemporaryDirectory()/xfinder-archive-preview-<uuid>`) and
    /// hands its extracted URL to `QLPreviewPanel`.
    func toggleArchiveQuickLook() {
        ArchiveQuickLookController.shared.toggle(for: self)
    }
}

@MainActor final class ArchiveQuickLookController {
    static let shared = ArchiveQuickLookController()

    private let dataSource = SlideshowDataSource()
    private weak var activeModel: BrowserWindowModel?
    private var generation: UInt64 = 0

    private init() {}

    func toggle(for model: BrowserWindowModel) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, activeModel === model, panel.dataSource === dataSource {
            panel.orderOut(nil)
            activeModel = nil
            generation &+= 1
            return
        }
        activeModel = model
        dataSource.hostWindow = BrowserWindowController.shared.window(for: model)
        presentSelection(of: model, makeKey: true)
        observeSelection(of: model)
    }

    func bind(to panel: QLPreviewPanel, model: BrowserWindowModel) {
        activeModel = model
        dataSource.hostWindow = BrowserWindowController.shared.window(for: model)
        panel.dataSource = dataSource
        panel.delegate = dataSource
        presentSelection(of: model, makeKey: false)
        observeSelection(of: model)
    }

    func unbind(from panel: QLPreviewPanel) {
        if panel.dataSource === dataSource {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    private func presentSelection(of model: BrowserWindowModel, makeKey: Bool) {
        generation &+= 1
        let gen = generation
        let pane = model.active
        guard let entry = pane.selectedEntries.first,
              let loc = ArchiveTreeRules.parseArchiveVirtualPath(entry.path),
              !loc.innerPath.isEmpty
        else {
            if !makeKey, let panel = QLPreviewPanel.shared(), panel.dataSource === dataSource {
                dataSource.items = []
                panel.reloadData()
            } else if makeKey {
                model.banner = "Chọn một tệp trong tệp nén để xem nhanh"
            }
            return
        }

        if entry.isFolderLike {
            // For a virtual folder inside an archive, show the archive itself in Quick Look rather than doing nothing.
            if let panel = QLPreviewPanel.shared() {
                dataSource.items = [URL(fileURLWithPath: loc.archivePath)]
                panel.dataSource = dataSource
                panel.delegate = dataSource
                if makeKey {
                    panel.updateController()
                    panel.reloadData()
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.reloadData()
                }
            }
            return
        }

        let scope = pane.tabID.raw
        Task { @MainActor [weak self, weak model] in
            guard let self else { return }
            do {
                let extractedURL = try await ArchiveBrowseSession.shared.previewFileURL(
                    archivePath: loc.archivePath,
                    innerPath: loc.innerPath,
                    scope: scope
                )
                guard self.generation == gen, let model, self.activeModel === model,
                      let panel = QLPreviewPanel.shared()
                else { return }
                self.dataSource.items = [extractedURL]
                panel.dataSource = self.dataSource
                panel.delegate = self.dataSource
                if makeKey {
                    panel.updateController()
                    panel.reloadData()
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.reloadData()
                }
            } catch {
                guard self.generation == gen, let model else { return }
                model.banner = "Không xem trước được mục trong tệp nén"
            }
        }
    }

    private func observeSelection(of model: BrowserWindowModel) {
        withObservationTracking {
            _ = model.active.selection
            _ = model.active.path
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.activeModel === model,
                      let panel = QLPreviewPanel.shared(), panel.isVisible, panel.dataSource === self.dataSource
                else { return }
                if !ArchiveTreeRules.isArchiveVirtualPath(model.active.path) {
                    panel.orderOut(nil)
                    self.activeModel = nil
                    return
                }
                self.presentSelection(of: model, makeKey: false)
                self.observeSelection(of: model)
            }
        }
    }
}

/// Full-screen `QLPreviewPanel` slideshow (⌥⌘Y): the selection when there is one, otherwise every image in the
/// pane's current folder (contract: "full screen over the selection or the folder images"). A singleton like
/// `BrowserWindowController`/`FileIconCache` — the panel itself is a system-wide singleton, so only one slideshow
/// can be driving it at a time regardless of which browser window is key.
@MainActor final class PreviewSlideshow {
    static let shared = PreviewSlideshow()

    private let dataSource = SlideshowDataSource()

    private init() {}

    /// The items a slideshow for `pane` would show, without starting anything — used by `canPerform` so the
    /// toolbar/menu/palette can grey the command out instead of opening an empty full-screen panel. Both branches
    /// filter to images: a slideshow is a sequence of pictures (job sentence: "full-screen slideshow of images"),
    /// so a folder or document caught in a multi-item selection shouldn't ride along into `QLPreviewPanel` as a
    /// slideshow frame — bug fixed during review (only the "nothing selected → whole folder" fallback filtered
    /// before; selecting one non-image file used to report `canPerform == true` and open a one-item "slideshow"
    /// of that document instead of greying the command out).
    static func items(for pane: PaneState) -> [URL] {
        let source = pane.selectedEntries.isEmpty ? pane.entries : IndexedEntries(pane.selectedEntries)
        return source.filter(Self.isImage).map { URL(fileURLWithPath: $0.path) }
    }

    @discardableResult
    func start(for pane: PaneState) -> Bool {
        let items = Self.items(for: pane)
        guard !items.isEmpty, let panel = QLPreviewPanel.shared() else { return false }
        dataSource.items = items
        panel.dataSource = dataSource
        panel.reloadData()
        _ = panel.enterFullScreenMode(NSScreen.main, withOptions: nil)
        return true
    }

    private static func isImage(_ entry: DirectoryEntry) -> Bool {
        guard !entry.ext.isEmpty, let type = UTType(filenameExtension: entry.ext) else { return false }
        return type.conforms(to: .image)
    }
}

/// Not `@MainActor`: `QLPreviewPanelDataSource` is a plain (non-isolated) AppKit protocol, and Swift 6 rejects a
/// main-actor type conforming to a non-isolated protocol — same reason `BrowserQuickLookController` (owned by
/// `BrowserWindowController.swift`) and `ClipboardQLController` are not `@MainActor` either. `items` is written
/// and read only from the main thread in practice (every caller above is `@MainActor`).
private final class SlideshowDataSource: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate, @unchecked Sendable {
    var items: [URL] = []
    nonisolated(unsafe) weak var hostWindow: NSWindow?

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        guard items.indices.contains(index) else { return nil }
        return items[index] as QLPreviewItem
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        switch event.keyCode {
        case 123, 124, 125, 126:
            let win = hostWindow
            MainActor.assumeIsolated {
                if let current = NSApp.currentEvent {
                    win?.firstResponder?.keyDown(with: current)
                }
            }
            return true
        default:
            return false
        }
    }
}
