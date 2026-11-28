import SwiftUI

/// Compact menu-bar entry points for features that do not live in Notch tabs.
struct MenubarPanelView: View {
    let onClose: () -> Void
    @State private var hoveredRow: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous))
                Text("XFinder")
                    .font(XFinderTokens.Font.sectionTitle)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 4)

            VStack(spacing: 2) {
                if BrowserSettings.isEnabled {
                    actionRow("Trình duyệt tệp", symbol: "square.split.2x2") {
                        onClose()
                        BrowserWindowController.shared.openWindow(path: nil)
                    }
                }

                actionRow("Gỡ ứng dụng", symbol: "xmark.bin") {
                    onClose()
                    AppState.shared.navigate(to: .uninstaller)
                }

                actionRow("Cài đặt…", symbol: "gearshape") {
                    onClose()
                    AppState.shared.navigate(to: .dashboard)
                }

                SettingsDivider()
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)

                actionRow("Thoát", symbol: "power", opensWindow: false, destructive: true) {
                    onClose()
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .padding(10)
        .frame(width: MenubarPanelRules.panelWidth, height: MenubarPanelRules.panelHeight)
        .background(XFinderTokens.Fill.window)
    }

    private func actionRow(_ title: String, symbol: String, opensWindow: Bool = true, destructive: Bool = false,
                           action: @escaping () -> Void) -> some View {
        let hovered = hoveredRow == title
        let tint: Color = destructive && hovered ? .red : (hovered ? .primary : .secondary)
        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 20, alignment: .center)
                Text(L10n.t(title))
                    .font(XFinderTokens.Font.row)
                    .foregroundStyle(destructive && hovered ? .red : .primary)
                Spacer()
                if opensWindow {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            hoveredRow = over ? title : (hoveredRow == title ? nil : hoveredRow)
        }
    }
}
