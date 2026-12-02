import AppKit
import SwiftUI

/// XF-T42-W5c — Browser entry to Storage Treemap, reusing `StorageScanEngine` and `StorageTreeRules` (`XF-T35`)
/// with squarified tile layout from `TreemapLayoutRules`.
@MainActor
final class TreemapWindowController: NSObject, NSWindowDelegate {
    static let shared = TreemapWindowController()

    private static let defaultSize = NSSize(width: 760, height: 520)
    private static let minSize = NSSize(width: 600, height: 420)

    private struct Entry {
        let window: NSWindow
        let model: BrowserTreemapModel
    }

    private var windows: [ObjectIdentifier: Entry] = [:]

    private override init() { super.init() }

    func show(folderPath: String, pane: PaneState? = nil) {
        let standardized = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        if let existing = windows.values.first(where: { $0.model.rootPath == standardized }) {
            existing.model.pane = pane
            existing.window.makeKeyAndOrderFront(nil)
            return
        }

        let model = BrowserTreemapModel(rootPath: standardized, pane: pane)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.title = "\(L10n.t("Dung lượng — "))\((standardized as NSString).lastPathComponent)"
        panel.delegate = self
        panel.contentMinSize = Self.minSize

        let view = TreemapView(model: model, onClose: { [weak panel] in
            panel?.close()
        })
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.center()

        windows[ObjectIdentifier(panel)] = Entry(window: panel, model: model)
        model.startScan()
        panel.makeKeyAndOrderFront(nil)
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        let key = ObjectIdentifier(closing)
        runOnMainActor { [weak self] in
            guard let self else { return }
            self.windows[key]?.model.cancel()
            self.windows.removeValue(forKey: key)
        }
    }
}

// MARK: - Model

@MainActor
@Observable
final class BrowserTreemapModel {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case cancelled
        case failed
    }

    let rootPath: String
    weak var pane: PaneState?

    private(set) var phase: Phase = .idle
    private(set) var progress: StorageScanProgress?
    private(set) var result: StorageScanResult?
    var currentNodeID: Int = 0
    var selectedNodeID: Int?
    var hoveredNodeID: Int?

    private var runID = UUID()
    private var scanTask: Task<Void, Never>?

    init(rootPath: String, pane: PaneState?) {
        self.rootPath = rootPath
        self.pane = pane
    }

    var isScanning: Bool { phase == .scanning }

    var tree: StorageTree? { result?.tree }

    func startScan() {
        scanTask?.cancel()
        let token = UUID()
        runID = token
        currentNodeID = 0
        selectedNodeID = nil
        hoveredNodeID = nil
        result = nil
        progress = StorageScanProgress(visitedEntries: 0, fileCount: 0, skippedCount: 0, currentRelativePath: "")
        phase = .scanning

        let rootURL = URL(fileURLWithPath: rootPath)
        scanTask = Task { [weak self] in
            let outcome = await StorageScanEngine.scan(rootURL: rootURL) { [weak self] prog in
                Task { @MainActor [weak self] in
                    guard let self, self.runID == token, self.phase == .scanning else { return }
                    self.progress = prog
                }
            }
            guard let self, self.runID == token else { return }
            self.result = outcome
            self.progress = StorageScanProgress(
                visitedEntries: outcome.visitedEntries,
                fileCount: outcome.fileCount,
                skippedCount: outcome.skippedCount,
                currentRelativePath: self.progress?.currentRelativePath ?? ""
            )
            switch outcome.status {
            case .completed, .partial:
                self.phase = .ready
            case .cancelled:
                self.phase = .cancelled
            case .failed:
                self.phase = .failed
            }
            self.scanTask = nil
        }
    }

    func cancel() {
        scanTask?.cancel()
        scanTask = nil
        if phase == .scanning {
            phase = .cancelled
        }
    }

    func breadcrumbs(in tree: StorageTree) -> [StorageTreeNode] {
        guard tree.nodes.indices.contains(currentNodeID) else { return [] }
        var chain: [StorageTreeNode] = []
        var cursor: Int? = currentNodeID
        var safety = 0
        while let id = cursor, tree.nodes.indices.contains(id), safety < 1024 {
            chain.append(tree.nodes[id])
            cursor = tree.nodes[id].parent
            safety += 1
        }
        return chain.reversed()
    }

    func navigateUp(in tree: StorageTree) {
        guard tree.nodes.indices.contains(currentNodeID),
              let parent = tree.nodes[currentNodeID].parent,
              tree.nodes.indices.contains(parent) else { return }
        currentNodeID = parent
        selectedNodeID = nil
        hoveredNodeID = nil
    }

    func drillInto(_ nodeID: Int, in tree: StorageTree) {
        guard tree.nodes.indices.contains(nodeID) else { return }
        let node = tree.nodes[nodeID]
        if node.isDirectory, !node.children.isEmpty {
            currentNodeID = nodeID
            selectedNodeID = nil
            hoveredNodeID = nil
        } else {
            selectedNodeID = nodeID
        }
    }

    func fullPath(for node: StorageTreeNode) -> String {
        guard !node.path.isEmpty else { return rootPath }
        return (rootPath as NSString).appendingPathComponent(node.path)
    }
}

// MARK: - View

struct TreemapView: View {
    @Bindable var model: BrowserTreemapModel
    var onClose: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.row) {
            headerBar

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            footerBar
        }
        .padding(XFinderTokens.Space.page)
        .background(XFinderTokens.Fill.window)
    }

    // MARK: - Header & Breadcrumbs

    private var headerBar: some View {
        HStack(spacing: XFinderTokens.Space.inline) {
            if let tree = model.tree, tree.nodes.indices.contains(model.currentNodeID) {
                Button {
                    model.navigateUp(in: tree)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(XFinderTokens.Font.row)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.currentNodeID == 0)
                .help(L10n.t("Lùi về thư mục cha"))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        let crumbs = model.breadcrumbs(in: tree)
                        ForEach(Array(crumbs.enumerated()), id: \.element.id) { index, crumb in
                            if index > 0 {
                                Image(systemName: "chevron.right")
                                    .font(XFinderTokens.Font.caption)
                                    .foregroundColor(.secondary)
                            }
                            Button {
                                model.currentNodeID = crumb.id
                                model.selectedNodeID = nil
                            } label: {
                                Text(crumb.name)
                                    .font(crumb.id == model.currentNodeID ? XFinderTokens.Font.row : XFinderTokens.Font.rowValue)
                                    .foregroundColor(crumb.id == model.currentNodeID ? .primary : .secondary)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Spacer()

                let current = tree.nodes[model.currentNodeID]
                Text(formatBytes(current.bytes))
                    .font(XFinderTokens.Font.mono)
                    .foregroundColor(.secondary)
            } else {
                Image(systemName: "chart.bar.doc.horizontal")
                    .font(XFinderTokens.Font.sectionIcon)
                    .foregroundColor(.secondary)
                Text((model.rootPath as NSString).lastPathComponent)
                    .font(XFinderTokens.Font.sectionTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }

            if model.isScanning {
                Button(L10n.t("Huỷ quét")) {
                    model.cancel()
                }
                .controlSize(.small)
            } else {
                Button(L10n.t("Quét lại")) {
                    model.startScan()
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: - Main Content

    @ViewBuilder
    private var contentArea: some View {
        switch model.phase {
        case .idle, .scanning:
            scanningView
        case .cancelled:
            statusPlaceholder(
                symbol: "stop.circle",
                title: L10n.t("Đã huỷ quét"),
                detail: L10n.t("Bấm Quét lại để phân tích dung lượng thư mục này.")
            )
        case .failed:
            statusPlaceholder(
                symbol: "exclamationmark.triangle",
                title: L10n.t("Không thể quét thư mục"),
                detail: failureMessage(model.result?.failure)
            )
        case .ready:
            if let tree = model.tree,
               tree.nodes.indices.contains(model.currentNodeID) {
                let parentNode = tree.nodes[model.currentNodeID]
                let childItems: [TreemapItem<Int>] = parentNode.children.compactMap { childID in
                    guard tree.nodes.indices.contains(childID) else { return nil }
                    return TreemapItem(id: childID, bytes: tree.nodes[childID].bytes)
                }
                if parentNode.bytes <= 0 || childItems.allSatisfy({ $0.bytes <= 0 }) {
                    statusPlaceholder(
                        symbol: "folder",
                        title: L10n.t("Không có tệp nào để hiển thị"),
                        detail: L10n.t("Thư mục này trống hoặc chỉ chứa tệp 0 byte.")
                    )
                } else {
                    treemapCanvas(tree: tree, parentNode: parentNode, items: childItems)
                }
            } else {
                statusPlaceholder(
                    symbol: "folder",
                    title: L10n.t("Không có tệp nào để hiển thị"),
                    detail: ""
                )
            }
        }
    }

    private var scanningView: some View {
        VStack(spacing: XFinderTokens.Space.row) {
            Spacer()
            ProgressView()
                .controlSize(.regular)
            Text(L10n.t("Đang quét…"))
                .font(XFinderTokens.Font.row)
            if let progress = model.progress {
                Text("\(L10n.t("Đã quét "))\(progress.visitedEntries)\(L10n.t(" mục"))\(L10n.t(" · "))\(progress.fileCount)\(L10n.t(" tệp"))")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                if !progress.currentRelativePath.isEmpty {
                    Text(progress.currentRelativePath)
                        .font(XFinderTokens.Font.mono)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 460)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func statusPlaceholder(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: XFinderTokens.Space.tight) {
            Spacer()
            Image(systemName: symbol)
                .font(XFinderTokens.Font.pageIcon)
                .foregroundColor(.secondary)
            Text(title)
                .font(XFinderTokens.Font.row)
            if !detail.isEmpty {
                Text(detail)
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func treemapCanvas(
        tree: StorageTree,
        parentNode: StorageTreeNode,
        items: [TreemapItem<Int>]
    ) -> some View {
        GeometryReader { geo in
            let placed = TreemapLayoutRules.layout(
                items: items,
                width: Double(max(1, geo.size.width)),
                height: Double(max(1, geo.size.height))
            )
            ZStack(alignment: .topLeading) {
                ForEach(placed) { tile in
                    if tree.nodes.indices.contains(tile.id) {
                        tileView(
                            tile: tile,
                            node: tree.nodes[tile.id],
                            parentBytes: parentNode.bytes,
                            tree: tree
                        )
                    }
                }
            }
        }
    }

    private func tileView(
        tile: PlacedTreemapItem<Int>,
        node: StorageTreeNode,
        parentBytes: Int64,
        tree: StorageTree
    ) -> some View {
        let isHovered = model.hoveredNodeID == node.id
        let isSelected = model.selectedNodeID == node.id
        let w = CGFloat(max(0, tile.rect.width))
        let h = CGFloat(max(0, tile.rect.height))
        let insetW = max(0, w - 2)
        let insetH = max(0, h - 2)

        return Button {
            model.drillInto(node.id, in: tree)
        } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous)
                    .fill(tileColor(for: node, highlighted: isHovered || isSelected))
                    .overlay(
                        RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous)
                            .stroke(isSelected ? Color.white : Color.white.opacity(isHovered ? 0.65 : 0.16),
                                    lineWidth: isSelected ? 2 : 1)
                    )

                if insetW >= 54 && insetH >= 22 {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if node.isDirectory {
                                Image(systemName: "folder.fill")
                                    .font(XFinderTokens.Font.caption)
                                    .foregroundColor(.white.opacity(0.9))
                            }
                            Text(nodeTitle(node))
                                .font(XFinderTokens.Font.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if insetH >= 38 {
                            Text(formatBytes(node.bytes))
                                .font(XFinderTokens.Font.caption)
                                .foregroundColor(.white.opacity(0.85))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, XFinderTokens.Space.tight)
                    .padding(.vertical, 4)
                }
            }
            .frame(width: insetW, height: insetH, alignment: .topLeading)
        }
        .buttonStyle(.plain)
        .position(x: CGFloat(tile.rect.x) + w / 2, y: CGFloat(tile.rect.y) + h / 2)
        .onHover { hovering in
            if hovering {
                model.hoveredNodeID = node.id
            } else if model.hoveredNodeID == node.id {
                model.hoveredNodeID = nil
            }
        }
        .help(tileTooltip(node: node, parentBytes: parentBytes))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: XFinderTokens.Space.inline) {
            if let tree = model.tree,
               let focusID = model.hoveredNodeID ?? model.selectedNodeID,
               tree.nodes.indices.contains(focusID) {
                let node = tree.nodes[focusID]
                Image(systemName: node.isDirectory ? "folder.fill" : (node.isAggregate ? "square.stack.3d.up" : "doc"))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                Text(nodeTitle(node))
                    .font(XFinderTokens.Font.rowValue)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("·")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                Text(formatBytes(node.bytes))
                    .font(XFinderTokens.Font.mono)
                    .foregroundColor(.secondary)
                if node.isDirectory {
                    Text("\(L10n.t(" · "))\(node.fileCount)\(L10n.t(" tệp"))")
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                }
            } else if let result = model.result, model.phase == .ready {
                Text("\(L10n.t("Tổng dung lượng logic: "))\(formatBytes(result.logicalBytes))\(L10n.t(" · "))\(result.fileCount)\(L10n.t(" tệp"))")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                if result.skippedCount > 0 {
                    Text("\(L10n.t("Đã bỏ qua "))\(result.skippedCount)\(L10n.t(" mục"))")
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.orange)
                }
            } else {
                Text(model.rootPath)
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let tree = model.tree,
               tree.nodes.indices.contains(model.currentNodeID) {
                let targetNode = activeActionNode(in: tree)
                if !targetNode.isAggregate {
                    let targetPath = model.fullPath(for: targetNode)
                    if targetNode.isDirectory, let pane = model.pane {
                        Button(L10n.t("Mở trong trình duyệt")) {
                            pane.navigate(to: targetPath)
                            onClose?()
                        }
                        .controlSize(.small)
                    }
                    Button(L10n.t("Hiện trong Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: targetPath)])
                    }
                    .controlSize(.small)
                }
            }

            if let onClose {
                Button(L10n.t("Đóng")) {
                    onClose()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    // MARK: - Helpers

    private func activeActionNode(in tree: StorageTree) -> StorageTreeNode {
        if let selected = model.selectedNodeID, tree.nodes.indices.contains(selected) {
            return tree.nodes[selected]
        }
        return tree.nodes[model.currentNodeID]
    }

    private func nodeTitle(_ node: StorageTreeNode) -> String {
        if node.isAggregate {
            return String(format: L10n.t("%d tệp khác"), node.fileCount)
        }
        return node.name
    }

    private func tileTooltip(node: StorageTreeNode, parentBytes: Int64) -> String {
        let pct = parentBytes > 0 ? (Double(node.bytes) / Double(parentBytes)) * 100.0 : 0.0
        let pctText = String(format: "%.1f%%", pct)
        if node.isDirectory {
            return "\(nodeTitle(node)) — \(formatBytes(node.bytes)) (\(pctText), \(node.fileCount)\(L10n.t(" tệp")))"
        }
        return "\(nodeTitle(node)) — \(formatBytes(node.bytes)) (\(pctText))"
    }

    private func tileColor(for node: StorageTreeNode, highlighted: Bool) -> Color {
        if node.isAggregate {
            return Color(nsColor: .systemGray).opacity(highlighted ? 0.88 : 0.68)
        }
        let palette: [NSColor] = [
            .systemBlue, .systemTeal, .systemIndigo, .systemGreen,
            .systemOrange, .systemPurple, .systemPink, .systemCyan,
        ]
        var hash: UInt64 = 5381
        for byte in node.name.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let base = palette[Int(hash % UInt64(palette.count))]
        let alpha: Double = node.isDirectory ? (highlighted ? 0.92 : 0.78) : (highlighted ? 0.82 : 0.64)
        return Color(nsColor: base).opacity(alpha)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private func failureMessage(_ failure: StorageScanFailure?) -> String {
        switch failure {
        case .unavailableRoot: return L10n.t("Không thể truy cập thư mục đã chọn.")
        case .rootIsNotDirectory: return L10n.t("Mục đã chọn không phải là thư mục.")
        case .rootNotReadable: return L10n.t("Không có quyền đọc thư mục đã chọn.")
        case .rootCloudOnly: return L10n.t("Thư mục chỉ có trên đám mây. Hãy tải về trước khi quét.")
        case .none: return L10n.t("Không thể truy cập thư mục đã chọn.")
        }
    }
}
