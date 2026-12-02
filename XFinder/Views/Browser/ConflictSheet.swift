import SwiftUI

/// XF-T28 cluster E / XF-T30 W6 / XF-T42 W4 — the copy/move name-collision dialog:
/// - Single conflict (`prompt.items.count <= 1`): two-side comparison, "Mới hơn" badge, Merge option for folder-vs-folder,
///   and `Giữ cả hai` (default/Return), `Bỏ qua`, `Thay thế` (disabled when `!replaceAllowed`), `Dừng` (Esc).
/// - Multi-item pre-flight batch (`prompt.items.count > 1`): one consolidated conflict table before any byte is written,
///   allowing per-item selection (`Giữ cả hai` / `Bỏ qua` / `Thay thế`) or one-click batch policy + `Tiếp tục`.
struct ConflictSheet: View {
    let prompt: ConflictPrompt
    let queue: FileOperationQueue

    @State private var applyToAll = false
    @FocusState private var defaultFocus: Bool
    @State private var mergePlan: MergePlan?
    @State private var mergePolicy: MergePolicy = .keepBoth
    @State private var isPlanningMerge = false
    @State private var showMergePreview = false
    @State private var rowChoices: [String: ConflictChoice] = [:]

    private var isBatchMode: Bool { prompt.items.count > 1 }
    private var bothFolders: Bool { prompt.source.isFolder && prompt.destination.isFolder }
    private var anyReplaceAllowed: Bool { prompt.items.contains(where: \.replaceAllowed) }

    var body: some View {
        Group {
            if isBatchMode {
                batchConflictBody
            } else {
                singleConflictBody
            }
        }
        .padding(XFinderTokens.Space.section)
        .frame(width: isBatchMode ? 560 : 440)
        .onAppear {
            if rowChoices.isEmpty {
                var initial: [String: ConflictChoice] = [:]
                for item in prompt.items {
                    initial[item.sourcePath] = .keepBoth
                }
                rowChoices = initial
            }
            defaultFocus = true
        }
        .sheet(isPresented: $showMergePreview) {
            if let plan = mergePlan {
                MergePreviewSheet(
                    plan: plan,
                    initialPolicy: mergePolicy,
                    onPolicyChange: { newPolicy in
                        mergePolicy = newPolicy
                        planMerge()
                    },
                    onConfirm: { policy, applyMergeToAll in
                        mergePolicy = policy
                        showMergePreview = false
                        queue.resolveConflict(.skip, applyToAll: applyMergeToAll || applyToAll)
                        runMerge()
                    },
                    onCancel: { showMergePreview = false }
                )
            }
        }
    }

    // MARK: - Single conflict view

    private var singleConflictBody: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.section) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("Đã có tệp trùng tên"))
                    .font(XFinderTokens.Font.sectionTitle)
                Text(L10n.t("Chọn cách xử lý cho mục này."))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
            }

            HStack(alignment: .top, spacing: XFinderTokens.Space.section) {
                sideView(title: L10n.t("Mục đang chép"), side: prompt.source)
                sideView(title: L10n.t("Mục đã có"), side: prompt.destination)
            }

            if prompt.remaining > 0 {
                Toggle(isOn: $applyToAll) {
                    Text("\(L10n.t("Áp dụng cho tất cả"))\(L10n.t(" ("))\(prompt.remaining)\(L10n.t(" còn lại)"))")
                }
                .toggleStyle(.checkbox)
                .font(XFinderTokens.Font.caption)
            }

            HStack {
                Button(L10n.t("Dừng")) {
                    queue.resolveConflict(.stop, applyToAll: applyToAll)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if bothFolders {
                    Button(L10n.t("Gộp…")) { startMerge() }
                        .disabled(isPlanningMerge)
                }

                Button(L10n.t("Bỏ qua")) {
                    queue.resolveConflict(.skip, applyToAll: applyToAll)
                }

                Button(L10n.t("Thay thế")) {
                    queue.resolveConflict(.replace, applyToAll: applyToAll)
                }
                .foregroundColor(.red)
                .disabled(!prompt.replaceAllowed)

                Button(L10n.t("Giữ cả hai")) {
                    queue.resolveConflict(.keepBoth, applyToAll: applyToAll)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .focused($defaultFocus)
            }
        }
    }

    // MARK: - Pre-flight batch conflict table

    private var batchConflictBody: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.section) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Đã có tệp trùng tên"))
                        .font(XFinderTokens.Font.sectionTitle)
                    Text(L10n.t("Chọn cách xử lý trước khi bắt đầu chép."))
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text("\(prompt.items.count)\(L10n.t(" mục trùng tên"))")
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: XFinderTokens.Space.tight) {
                Button(L10n.t("Giữ cả hai cho tất cả")) {
                    setAllChoices(.keepBoth)
                }
                Button(L10n.t("Bỏ qua tất cả")) {
                    setAllChoices(.skip)
                }
                Button(L10n.t("Thay thế tất cả")) {
                    setAllChoices(.replace)
                }
                .disabled(!anyReplaceAllowed)
                Spacer()
            }
            .font(XFinderTokens.Font.caption)
            .buttonStyle(.borderless)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
                    ForEach(prompt.items) { item in
                        batchConflictRow(item)
                    }
                }
            }
            .frame(maxHeight: 280)

            HStack {
                Button(L10n.t("Dừng")) {
                    queue.resolveConflict(.stop, applyToAll: true)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(L10n.t("Tiếp tục")) {
                    submitBatchChoices()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .focused($defaultFocus)
            }
        }
    }

    private func batchConflictRow(_ item: CopyPlanRules.ConflictItem) -> some View {
        HStack(alignment: .center, spacing: XFinderTokens.Space.row) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text((item.sourcePath as NSString).lastPathComponent)
                        .font(XFinderTokens.Font.row)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.sourceIsNewer {
                        Text(L10n.t("Mới hơn"))
                            .font(XFinderTokens.Font.caption)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(XFinderTokens.Fill.focus))
                    }
                }
                HStack(spacing: 6) {
                    Text(item.sourceIsFolder ? L10n.t("Thư mục") : ByteCountFormatter.string(fromByteCount: item.sourceSize, countStyle: .file))
                    Text("→")
                    Text(item.destinationIsFolder ? L10n.t("Thư mục") : ByteCountFormatter.string(fromByteCount: item.destinationSize, countStyle: .file))
                }
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)
            }
            Spacer()
            Picker("", selection: binding(for: item)) {
                Text(L10n.t("Giữ cả hai")).tag(ConflictChoice.keepBoth)
                Text(L10n.t("Bỏ qua")).tag(ConflictChoice.skip)
                if item.replaceAllowed {
                    Text(L10n.t("Thay thế")).tag(ConflictChoice.replace)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 140)
        }
        .settingsRow()
    }

    private func binding(for item: CopyPlanRules.ConflictItem) -> Binding<ConflictChoice> {
        Binding(
            get: {
                let current = rowChoices[item.sourcePath] ?? .keepBoth
                return CopyPlanRules.effectiveChoice(current, replaceAllowed: item.replaceAllowed)
            },
            set: { newValue in
                rowChoices[item.sourcePath] = CopyPlanRules.effectiveChoice(newValue, replaceAllowed: item.replaceAllowed)
            }
        )
    }

    private func setAllChoices(_ choice: ConflictChoice) {
        var next = rowChoices
        for item in prompt.items {
            next[item.sourcePath] = CopyPlanRules.effectiveChoice(choice, replaceAllowed: item.replaceAllowed)
        }
        rowChoices = next
    }

    private func submitBatchChoices() {
        var resolved: [String: ConflictChoice] = [:]
        for item in prompt.items {
            let raw = rowChoices[item.sourcePath] ?? .keepBoth
            resolved[item.sourcePath] = CopyPlanRules.effectiveChoice(raw, replaceAllowed: item.replaceAllowed)
        }
        queue.resolveConflicts(resolved)
    }

    // MARK: - Folder merge

    /// "Gộp…": plans the merge off-main through `FolderMergeController.preview` (refused for nested folders or the same
    /// folder), re-plans when the policy changes, and runs the approved plan.
    private func startMerge() {
        isPlanningMerge = true
        FolderMergeController.shared.preview(source: prompt.source.path, destination: prompt.destination.path,
                                             policy: mergePolicy) { plan, _ in
            isPlanningMerge = false
            guard let plan else { return }
            mergePlan = plan
            showMergePreview = true
        }
    }

    private func planMerge() {
        isPlanningMerge = true
        FolderMergeController.shared.replan(source: prompt.source.path, destination: prompt.destination.path,
                                            policy: mergePolicy) { plan in
            isPlanningMerge = false
            mergePlan = plan
        }
    }

    /// Queues the merge with the confirmed policy; the queue re-plans at run time (the preview may be stale).
    private func runMerge() {
        FolderMergeController.shared.enqueue(source: prompt.source.path, destination: prompt.destination.path, policy: mergePolicy)
    }

    private func sideView(title: String, side: ConflictPrompt.Side) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title)
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                if side.isNewer {
                    Text(L10n.t("Mới hơn"))
                        .font(XFinderTokens.Font.caption)
                        .padding(.horizontal, 4)
                        .background(Capsule().fill(XFinderTokens.Fill.focus))
                }
            }
            Text((side.path as NSString).lastPathComponent)
                .font(XFinderTokens.Font.row)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(side.isFolder ? L10n.t("Thư mục") : ByteCountFormatter.string(fromByteCount: side.size, countStyle: .file))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)
            Text(side.modified, style: .date)
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
