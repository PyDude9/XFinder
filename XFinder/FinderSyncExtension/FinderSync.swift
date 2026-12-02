import Cocoa
import FinderSync

/// Finder Sync Extension cho XFinder.
///
/// Thêm một mục vào menu chuột phải của Finder (và nút toolbar) để chuyển
/// file/thư mục đang chọn sang XFinder — ví dụ thêm vào Khay thả hoặc gửi tới thiết bị.
class FinderSync: FIFinderSync {

    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override var toolbarItemName: String { "XFinder" }
    override var toolbarItemToolTip: String { "Gửi tới XFinder" }
    override var toolbarItemImage: NSImage {
        NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil) ?? NSImage()
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        switch menuKind {
        case .contextualMenuForItems, .contextualMenuForContainer, .toolbarItemMenu:
            return buildMenu()
        default:
            return NSMenu(title: "")
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "XFinder")

        let tray = NSMenuItem(title: "Thêm vào Khay thả XFinder",
                              action: #selector(addToDropTray(_:)), keyEquivalent: "")
        tray.target = self
        tray.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)
        menu.addItem(tray)

        let sendDevice = NSMenuItem(title: "Gửi tới thiết bị qua XFinder",
                                    action: #selector(sendToDevice(_:)), keyEquivalent: "")
        sendDevice.target = self
        sendDevice.image = NSImage(systemSymbolName: "laptopcomputer.and.iphone", accessibilityDescription: nil)
        menu.addItem(sendDevice)

        let reveal = NSMenuItem(title: "Hiện trong Finder",
                                action: #selector(reveal(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.image = NSImage(systemSymbolName: "arrow.up.doc", accessibilityDescription: nil)
        menu.addItem(reveal)

        return menu
    }

    @objc private func addToDropTray(_ sender: Any?) {
        for url in selectedURLs() {
            openMainApp(host: "droptray-add", path: url.path)
        }
    }

    @objc private func sendToDevice(_ sender: Any?) {
        for url in selectedURLs() {
            openMainApp(host: "device-send", path: url.path)
        }
    }

    @objc private func reveal(_ sender: Any?) {
        let urls = selectedURLs()
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    private func selectedURLs() -> [URL] {
        (FIFinderSyncController.default().selectedItemURLs() as? [URL]) ?? []
    }

    private func openMainApp(host: String, path: String) {
        let q = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
        if let url = URL(string: "xfinder://\(host)?path=\(q)") {
            NSWorkspace.shared.open(url)
        }
    }
}
