import SwiftUI
import AppKit

/// UI của bảng lệnh toàn cục — y như Spotlight/Raycast/TinyCast: ô tìm trên
/// cùng, danh sách kết quả phẳng bên dưới, dòng đang chọn nổi bật.
/// Dùng chung `QuickSearchEngine` với khối Tìm nhanh trong trang Tìm kiếm.
struct QuickSearchPanelView: View {
    @State private var controller = QuickSearchPanelController.shared
    @State private var engine = QuickSearchEngine.shared
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Ô tìm
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary).font(.system(size: 16))

                TextField(L10n.t("Tìm kiếm…"),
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

            // Kết quả
            if engine.results.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(engine.results.enumerated()), id: \.offset) { index, result in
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
                        withAnimation(.easeOut(duration: 0.12)) {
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

    private func refocusField() {
        fieldFocused = true
        // Focus trong `.nonactivatingPanel` có thể trễ một nhịp; đặt lại
        // sau 0.08s để gõ ngay khi panel vừa mở hoặc tái sử dụng.
        Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            fieldFocused = true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            if controller.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Image(systemName: "command.circle")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundColor(.secondary.opacity(0.75))
                Text(L10n.t("Gõ để tìm — ứng dụng, tập tin, quicklink, phép tính"))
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
            Text(L10n.t("↵ mở · ⌘1–9 mở nhanh · ↑/↓ di chuyển · Esc đóng"))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.75))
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
}

/// Một dòng kết quả trong bảng lệnh: icon + tên + mô tả + nhãn loại,
/// nền xanh khi đang được chọn.
struct QuickSearchPanelRow: View {
    let result: QuickSearchResult
    let isSelected: Bool
    var shortcutNumber: Int? = nil

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon = result.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: result.type.symbolName)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 24, height: 24)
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