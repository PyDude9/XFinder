import AppKit
import SwiftUI

/// XF-T42-W5b — Window controller and SwiftUI sheet for Folder Auto-Organizer: toggleable starter/custom rules,
/// custom `extension -> subfolder` quick builder, and a live Dry-Run Preview table before applying via
/// `FileOperationQueue.shared` (`⌘Z` undoable).
@MainActor
final class FolderOrganizerWindowController: NSObject, NSWindowDelegate {
    static let shared = FolderOrganizerWindowController()

    private static let defaultSize = NSSize(width: 840, height: 540)
    private static let minSize = NSSize(width: 700, height: 440)

    private struct Entry {
        let window: NSWindow
        let model: FolderOrganizerViewModel
    }

    private var windows: [ObjectIdentifier: Entry] = [:]

    private override init() { super.init() }

    func show(folderPath: String, pane: PaneState? = nil) {
        let standardized = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        if let existing = windows.values.first(where: { $0.model.folderPath == standardized }) {
            existing.model.pane = pane
            existing.model.refresh()
            existing.window.makeKeyAndOrderFront(nil)
            return
        }

        let model = FolderOrganizerViewModel(folderPath: standardized, pane: pane)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.title = "\(L10n.t("Dọn thư mục — "))\((standardized as NSString).lastPathComponent)"
        panel.delegate = self
        panel.contentMinSize = Self.minSize

        let sheet = FolderOrganizerSheet(model: model, onClose: { [weak panel] in
            panel?.close()
        })
        let hosting = NSHostingView(rootView: sheet)
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.center()

        windows[ObjectIdentifier(panel)] = Entry(window: panel, model: model)
        model.refresh()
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

// MARK: - View Model

@MainActor
@Observable
final class FolderOrganizerViewModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    let folderPath: String
    weak var pane: PaneState?

    private(set) var phase: Phase = .loading
    private(set) var isWritable: Bool = true
    private(set) var plan: OrganizePlan = OrganizePlan(steps: [], skipped: [])

    var customName: String = ""
    var customExtensions: String = ""
    var customSubfolder: String = ""
    var ruleErrorKey: String?
    var applyErrorKey: String?

    private var snapshot: FolderOrganizerStore.FolderSnapshot?
    private var loadToken = UUID()
    private var loadTask: Task<Void, Never>?

    init(folderPath: String, pane: PaneState? = nil) {
        self.folderPath = folderPath
        self.pane = pane
    }

    var canApply: Bool {
        phase == .ready && isWritable && !plan.steps.isEmpty
    }

    func refresh() {
        loadTask?.cancel()
        let token = UUID()
        loadToken = token
        applyErrorKey = nil
        phase = .loading

        let path = folderPath
        let currentRules = FolderOrganizerStore.shared.rules
        loadTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                FolderOrganizerStore.readFolderSnapshot(folderPath: path, rules: currentRules)
            }.value
            guard let self, self.loadToken == token else { return }
            switch outcome {
            case .failure(let readErr):
                self.snapshot = nil
                self.plan = OrganizePlan(steps: [], skipped: [])
                self.phase = .failed(readErr.messageKey)
            case .success(let snap):
                self.snapshot = snap
                self.isWritable = snap.isWritable
                self.recomputePlan()
                self.phase = .ready
            }
            self.loadTask = nil
        }
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
    }

    func toggleRule(_ rule: OrganizerRule, isEnabled: Bool) {
        FolderOrganizerStore.shared.setRuleEnabled(id: rule.id, isEnabled)
        applyErrorKey = nil
        recomputePlan()
    }

    func deleteRule(_ rule: OrganizerRule) {
        FolderOrganizerStore.shared.removeRule(id: rule.id)
        applyErrorKey = nil
        recomputePlan()
    }

    func resetRules() {
        FolderOrganizerStore.shared.resetToDefaults()
        ruleErrorKey = nil
        applyErrorKey = nil
        refresh()
    }

    func addCustomRule() {
        ruleErrorKey = nil
        applyErrorKey = nil
        let result = FolderOrganizerStore.shared.addCustomExtensionRule(
            name: customName,
            extensionsCSV: customExtensions,
            subfolderTemplate: customSubfolder
        )
        switch result {
        case .failure(let error):
            ruleErrorKey = error.messageKey
        case .success:
            customName = ""
            customExtensions = ""
            customSubfolder = ""
            // Re-read snapshot so any newly referenced target subfolder has its existing filenames loaded.
            refresh()
        }
    }

    func apply(onDismiss: () -> Void) {
        applyErrorKey = nil
        let targetPane = pane
        let outcome = FolderOrganizerStore.shared.apply(plan: plan, in: folderPath) { [weak targetPane] in
            targetPane?.reload()
        }
        switch outcome {
        case .failure(let err):
            applyErrorKey = err.messageKey
        case .success:
            pane?.reload()
            onDismiss()
        }
    }

    func relativeDestinationLabel(for step: OrganizeStep) -> String {
        switch step.action {
        case .moveToTrash:
            return L10n.t("Thùng rác")
        case .moveToSubfolder:
            let rootPrefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
            if step.resolvedTargetPath.hasPrefix(rootPrefix) {
                return String(step.resolvedTargetPath.dropFirst(rootPrefix.count))
            }
            return step.resolvedTargetPath
        }
    }

    private func recomputePlan() {
        guard let snap = snapshot else {
            plan = OrganizePlan(steps: [], skipped: [])
            return
        }
        plan = FolderOrganizerRules.plan(
            entries: snap.entries,
            rules: FolderOrganizerStore.shared.rules,
            now: Date(),
            existingNamesByFolder: snap.existingNamesByFolder,
            calendar: .current
        )
    }
}

// MARK: - Sheet View

struct FolderOrganizerSheet: View {
    @Bindable var model: FolderOrganizerViewModel
    var onClose: (() -> Void)? = nil

    private var store: FolderOrganizerStore { FolderOrganizerStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.row) {
            headerBar

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            HStack(alignment: .top, spacing: XFinderTokens.Space.inline) {
                rulesSidebar
                    .frame(width: 288)

                previewPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            footerBar
        }
        .padding(XFinderTokens.Space.page)
        .background(XFinderTokens.Fill.window)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: XFinderTokens.Space.inline) {
            Image(systemName: "tray.2.fill")
                .font(XFinderTokens.Font.sectionIcon)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: XFinderTokens.Space.tight) {
                    Text(L10n.t("Dọn thư mục theo luật"))
                        .font(XFinderTokens.Font.sectionTitle)
                    Text("·")
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                    Text((model.folderPath as NSString).lastPathComponent)
                        .font(XFinderTokens.Font.row)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(L10n.t("Xem trước mọi bước chuyển trước khi áp dụng — không bao giờ ghi đè tệp, hỗ trợ hoàn tác bằng ⌘Z."))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button(L10n.t("Làm mới")) {
                model.refresh()
            }
            .controlSize(.small)
            .disabled(model.phase == .loading)
        }
    }

    // MARK: - Left Column: Rules & Custom Builder

    private var rulesSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.t("Luật phân loại"))
                    .font(XFinderTokens.Font.row)
                Spacer()
                Button(L10n.t("Khôi phục mặc định")) {
                    model.resetRules()
                }
                .buttonStyle(.link)
                .font(XFinderTokens.Font.caption)
            }
            .padding(.horizontal, XFinderTokens.Space.row)
            .padding(.vertical, XFinderTokens.Space.tight)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(store.rules.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 {
                            Rectangle()
                                .fill(XFinderTokens.Fill.hairline)
                                .frame(height: 1)
                        }
                        ruleRow(rule)
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            customRuleForm
                .padding(XFinderTokens.Space.row)
        }
        .background(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .fill(XFinderTokens.Fill.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .stroke(XFinderTokens.Fill.hairline)
        )
    }

    private func ruleRow(_ rule: OrganizerRule) -> some View {
        HStack(alignment: .top, spacing: XFinderTokens.Space.tight) {
            Toggle(
                "",
                isOn: Binding(
                    get: { rule.isEnabled },
                    set: { model.toggleRule(rule, isEnabled: $0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t(rule.name))
                    .font(XFinderTokens.Font.rowValue)
                    .foregroundColor(rule.isEnabled ? .primary : .secondary)
                    .lineLimit(1)

                Text(ruleSummary(rule))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                model.deleteRule(rule)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.t("Xoá luật này"))
        }
        .padding(.horizontal, XFinderTokens.Space.row)
        .padding(.vertical, XFinderTokens.Space.tight)
    }

    private var customRuleForm: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
            Text(L10n.t("Thêm luật đuôi tệp"))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)

            TextField(L10n.t("Tên luật (tuỳ chọn)"), text: $model.customName)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            TextField(L10n.t("Đuôi tệp (vd: mp4, mov)"), text: $model.customExtensions)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            HStack(spacing: XFinderTokens.Space.tight) {
                TextField(L10n.t("Thư mục con (vd: Videos/{year})"), text: $model.customSubfolder)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { model.addCustomRule() }

                Button(L10n.t("Thêm")) {
                    model.addCustomRule()
                }
                .controlSize(.small)
            }

            if let errKey = model.ruleErrorKey {
                Text(L10n.t(errKey))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Right Column: Dry-Run Preview Table

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            previewSummaryHeader
                .padding(.horizontal, XFinderTokens.Space.row)
                .padding(.vertical, XFinderTokens.Space.tight)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            switch model.phase {
            case .loading:
                loadingPlaceholder
            case .failed(let messageKey):
                placeholderView(
                    symbol: "exclamationmark.triangle",
                    title: L10n.t(messageKey),
                    detail: ""
                )
            case .ready:
                if model.plan.steps.isEmpty {
                    placeholderView(
                        symbol: "checkmark.circle",
                        title: L10n.t("Không có tệp nào khớp luật đang bật."),
                        detail: L10n.t("Các tệp ẩn, thư mục con và tệp không khớp sẽ được giữ nguyên.")
                    )
                } else {
                    previewTable
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .fill(XFinderTokens.Fill.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .stroke(XFinderTokens.Fill.hairline)
        )
    }

    private var previewSummaryHeader: some View {
        HStack(spacing: XFinderTokens.Space.tight) {
            Text(L10n.t("Xem trước kết quả"))
                .font(XFinderTokens.Font.row)

            Text("\(L10n.t("Khớp "))\(model.plan.steps.count)\(L10n.t(" tệp"))")
                .font(XFinderTokens.Font.caption)
                .padding(.horizontal, XFinderTokens.Space.tight)
                .padding(.vertical, XFinderTokens.Space.hairline)
                .background(
                    RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous)
                        .fill(XFinderTokens.Fill.inset)
                )

            if model.plan.conflictRenameCount > 0 {
                Text("\(L10n.t("Tự đổi tên "))\(model.plan.conflictRenameCount)\(L10n.t(" mục trùng"))")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.orange)
                    .padding(.horizontal, XFinderTokens.Space.tight)
                    .padding(.vertical, XFinderTokens.Space.hairline)
                    .background(
                        RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous)
                            .fill(Color.orange.opacity(0.14))
                    )
            }

            if model.plan.trashCount > 0 {
                Text("\(L10n.t("Vào Thùng rác: "))\(model.plan.trashCount)")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, XFinderTokens.Space.tight)
                    .padding(.vertical, XFinderTokens.Space.hairline)
                    .background(
                        RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous)
                            .fill(Color.red.opacity(0.12))
                    )
            }

            Spacer()

            Text("\(L10n.t("Bỏ qua "))\(model.plan.skipped.count)\(L10n.t(" mục"))")
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)
        }
    }

    private var previewTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: XFinderTokens.Space.inline) {
                Text(L10n.t("Tệp nguồn"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("Đích dự kiến"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("Luật"))
                    .frame(width: 120, alignment: .trailing)
            }
            .font(XFinderTokens.Font.caption)
            .foregroundColor(.secondary)
            .padding(.horizontal, XFinderTokens.Space.row)
            .padding(.vertical, XFinderTokens.Space.tight)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.plan.steps.enumerated()), id: \.element.id) { index, step in
                        if index > 0 {
                            Rectangle()
                                .fill(XFinderTokens.Fill.hairline)
                                .frame(height: 1)
                        }
                        previewRow(step)
                    }
                }
            }
        }
    }

    private func previewRow(_ step: OrganizeStep) -> some View {
        let isTrash: Bool = {
            if case .moveToTrash = step.action { return true }
            return false
        }()

        return HStack(spacing: XFinderTokens.Space.inline) {
            HStack(spacing: XFinderTokens.Space.tight) {
                Image(systemName: "doc")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                Text(step.sourceName)
                    .font(XFinderTokens.Font.rowValue)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: XFinderTokens.Space.tight) {
                Image(systemName: isTrash ? "trash" : "arrow.right")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(isTrash ? .red : .secondary)

                Text(model.relativeDestinationLabel(for: step))
                    .font(XFinderTokens.Font.mono)
                    .foregroundColor(isTrash ? .red : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if step.conflictRenamed {
                    Text(L10n.t("Đổi tên tránh trùng"))
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.orange)
                        .padding(.horizontal, XFinderTokens.Space.tight)
                        .padding(.vertical, XFinderTokens.Space.hairline)
                        .background(
                            RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous)
                                .fill(Color.orange.opacity(0.14))
                        )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(L10n.t(step.ruleName))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 120, alignment: .trailing)
        }
        .padding(.horizontal, XFinderTokens.Space.row)
        .padding(.vertical, XFinderTokens.Space.tight)
    }

    private var loadingPlaceholder: some View {
        VStack(spacing: XFinderTokens.Space.row) {
            Spacer()
            ProgressView()
                .controlSize(.regular)
            Text(L10n.t("Đang lập kế hoạch xem trước…"))
                .font(XFinderTokens.Font.row)
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholderView(symbol: String, title: String, detail: String) -> some View {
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
                    .frame(maxWidth: 400)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: XFinderTokens.Space.inline) {
            if let applyErr = model.applyErrorKey {
                Text(L10n.t(applyErr))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.red)
                    .lineLimit(1)
            } else if !model.isWritable {
                Text(L10n.t("Không có quyền ghi vào thư mục này."))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.orange)
            } else {
                Text(L10n.t("Chế độ thủ công — tự động chạy nền mặc định tắt."))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if let onClose {
                Button(L10n.t("Đóng")) {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }

            Button(L10n.t("Áp dụng dọn thư mục")) {
                model.apply {
                    onClose?()
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canApply)
        }
    }

    // MARK: - Rule Summary Formatting

    private func ruleSummary(_ rule: OrganizerRule) -> String {
        var parts: [String] = []
        if !rule.extensions.isEmpty {
            let preview = rule.extensions.prefix(4).map { ".\($0)" }.joined(separator: ", ")
            parts.append(rule.extensions.count > 4 ? "\(preview)…" : preview)
        }
        if !rule.nameContains.trimmingCharacters(in: .whitespaces).isEmpty {
            parts.append("\"\(rule.nameContains)\"")
        }
        if let days = rule.olderThanDays {
            parts.append(">\(days)d")
        }
        let lhs = parts.isEmpty ? "*" : parts.joined(separator: " · ")
        let rhs: String
        switch rule.action {
        case .moveToSubfolder(let folder):
            rhs = folder
        case .moveToTrash:
            rhs = L10n.t("Thùng rác")
        }
        return "\(lhs) → \(rhs)"
    }
}
