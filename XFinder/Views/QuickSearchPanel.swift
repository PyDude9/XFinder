import SwiftUI
import AppKit

/// UI của Bảng lệnh toàn cục chuẩn TinyCast:
/// - Ô tìm + huy hiệu phạm vi đang lọc (`> Lệnh`, `Ứng dụng`, `Tập tin`, `Lệnh nhanh`, `Clipboard`).
/// - Trạng thái vừa mở hiện ngay ứng dụng hay dùng / đang chạy + thanh gợi ý phạm vi bấm nhanh.
/// - Mỗi dòng hiển thị chấm xanh khi app đang chạy, loại mục và phím mở nhanh `⌘1–9`.
/// - Thanh chân bảng hiển thị đúng phím tắt hành động cho dòng đang chọn (`↵`, `⌘↵`, `⌥↵`, `⌘C`).
struct QuickSearchPanelView: View {
    @State private var controller = QuickSearchPanelController.shared
    @State private var engine = QuickSearchEngine.shared
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Ô tìm + huy hiệu phạm vi
            HStack(spacing: 10) {
                Image(systemName: scopeSymbol)
                    .foregroundColor(scopeBadgeTitle == nil ? .secondary : .accentColor)
                    .font(.system(size: 16))

                if let badge = scopeBadgeTitle {
                    Text(badge)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.accentColor.opacity(0.14))
                        )
                }

                TextField(L10n.t("Tìm ứng dụng, lệnh, cửa sổ, phép tính, tập tin…"),
                          text: Bindable(controller).query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($fieldFocused)
                    .onChange(of: controller.query) { _, newValue in
                        controller.queryChanged(newValue)
                    }
                    .onSubmit { controller.executeSelected() }

                if engine.isSearching {
                    ProgressView().scaleEffect(0.6).controlSize(.small)
                }
                if !controller.query.isEmpty {
                    Button {
                        controller.query = ""
                        controller.queryChanged("")
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)

            Divider()

            // Thanh gợi ý phạm vi nhanh khi chưa gõ gì
            if controller.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                quickScopeBar
                Divider()
            }

            // Kết quả
            if engine.results.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(engine.results.enumerated()), id: \.element.id) { index, result in
                                QuickSearchPanelRow(
                                    result: result,
                                    isSelected: index == controller.selectedIndex,
                                    shortcutNumber: index < 9 ? index + 1 : nil
                                )
                                .id(index)
                                .onTapGesture {
                                    controller.selectedIndex = index
                                    controller.executeSelected()
                                }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: controller.selectedIndex) { _, newIndex in
                        withAnimation(.easeOut(duration: 0.10)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                }
            }

            Divider()
            footerBar
        }
        .frame(width: 640)
        .frame(maxHeight: .infinity)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .onAppear {
            refocusField()
            controller.updatePanelHeight(hasResults: !engine.results.isEmpty)
        }
        .onChange(of: controller.focusGeneration) { _, _ in
            refocusField()
        }
        .onChange(of: engine.results.isEmpty) { _, isEmpty in
            controller.updatePanelHeight(hasResults: !isEmpty)
        }
    }

    private var scopeSymbol: String {
        switch engine.activeScope {
        case .all: return "magnifyingglass"
        case .shell: return "terminal.fill"
        case .apps: return "square.grid.2x2.fill"
        case .files: return "doc.text.magnifyingglass"
        case .commands: return "bolt.circle.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        }
    }

    private var scopeBadgeTitle: String? {
        switch engine.activeScope {
        case .all: return nil
        case .shell: return L10n.t("Lệnh Terminal")
        case .apps: return L10n.t("Ứng dụng")
        case .files: return L10n.t("Tập tin")
        case .commands: return L10n.t("Lệnh nhanh")
        case .clipboard: return L10n.t("Clipboard")
        }
    }

    private var quickScopeBar: some View {
        HStack(spacing: 6) {
            scopeChip(prefix: "app ", label: L10n.t("Ứng dụng"))
            scopeChip(prefix: "c ", label: L10n.t("Lệnh nhanh"))
            scopeChip(prefix: "clip ", label: L10n.t("Clipboard"))
            scopeChip(prefix: "f ", label: L10n.t("Tập tin"))
            scopeChip(prefix: "> ", label: L10n.t("Lệnh Terminal"))
            Spacer()
            Text(L10n.t("Thường dùng"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(.secondary.opacity(0.7))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func scopeChip(prefix: String, label: String) -> some View {
        Button {
            controller.query = prefix
            controller.queryChanged(prefix)
            fieldFocused = true
        } label: {
            HStack(spacing: 4) {
                Text(prefix.trimmingCharacters(in: .whitespaces))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.accentColor)
                Text(label)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
    }

    private func refocusField() {
        fieldFocused = true
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if !fieldFocused { fieldFocused = true }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            if controller.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Image(systemName: "command.circle")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundColor(.secondary.opacity(0.75))
                Text(L10n.t("Gõ để tìm — ứng dụng, lệnh, cửa sổ, phép tính, tập tin"))
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
            } else if engine.isSearching {
                ProgressView().controlSize(.small)
            } else {
                Text(L10n.t("Không có mục nào khớp."))
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            Text(dynamicFooterHint)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.78))
                .lineLimit(1)
            Spacer()
            if !engine.results.isEmpty {
                Text("\(engine.results.count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(.secondary.opacity(0.65))
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 30)
    }

    private var dynamicFooterHint: String {
        guard let selected = controller.selectedResult else {
            return L10n.t("↵ mở · ⌘1–9 mở nhanh · ↑/↓ di chuyển · Esc đóng")
        }
        var parts: [String] = []
        let primary = selected.primaryActionLabelKey.map(L10n.t) ?? L10n.t("Mở")
        parts.append("↵ \(primary)")
        if let secKey = selected.secondaryActionLabelKey {
            parts.append("⌘↵ \(L10n.t(secKey))")
        }
        if selected.tertiaryAction != nil {
            parts.append("⌥↵ \(L10n.t("Thoát"))")
        }
        if selected.copyValue != nil {
            parts.append("⌘C \(L10n.t("Chép"))")
        }
        parts.append("⌘1–9")
        return parts.joined(separator: " · ")
    }
}

/// Một dòng kết quả trong bảng lệnh: icon + chấm xanh (nếu app đang chạy) + tên + mô tả + nhãn loại + phím `⌘1–9`.
struct QuickSearchPanelRow: View {
    let result: QuickSearchResult
    let isSelected: Bool
    var shortcutNumber: Int? = nil

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let icon = result.icon {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: result.symbolOverride ?? result.type.symbolName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(isSelected ? .accentColor : .secondary)
                    }
                }
                .frame(width: 24, height: 24)

                if result.isRunning {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Color.black.opacity(0.4), lineWidth: 1))
                        .offset(x: 2, y: 2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(result.subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(result.type.titleVI)
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(.secondary)
            if let n = shortcutNumber {
                Text("⌘\(n)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(isSelected ? 0.12 : 0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}
