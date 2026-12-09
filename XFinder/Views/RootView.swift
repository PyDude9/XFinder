import SwiftUI

struct RootView: View {
    @State private var appState = AppState.shared
    @State private var clipboardManager = ClipboardManager.shared
    @State private var systemMonitorManager = SystemMonitorManager.shared
    @State private var l10n = L10n.shared
    @ObservedObject private var permissionManager = PermissionManager.shared

    var body: some View {
        NavigationView {
            SidebarView(selection: $appState.selection)
                .environment(clipboardManager)
                // Fixed, not a range: with min/ideal/max the column re-negotiates
                // its width per page and the window visibly jumps when a long
                // row like "Đổi tên hàng loạt" is selected. P3: OneNotch's measured 220.
                .frame(width: XFinderTokens.Settings.sidebarWidth)

            // No notes column here: notes live in the screen-edge panel, and a
            // permanent sidebar repeated it on every settings page.
            VStack(spacing: 0) {
                if !permissionManager.isAccessibilityGranted {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 13))
                        Text(L10n.t("XFinder cần quyền Trợ năng để nhận cử chỉ"))
                            .font(.system(size: 12))
                        Spacer()
                        Button(L10n.t("Mở Cài đặt")) {
                            PermissionManager.shared.openAccessibilitySettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                    Divider()
                }

                DetailHostView(selection: appState.selection)
                    .environment(clipboardManager)
                    .environment(systemMonitorManager)
                    // `minWidth: 0` and `minHeight: 0, idealHeight: 0` are load-bearing:
                    // without them a page whose content has a large ideal width or height
                    // pushes the window wider or shifts the split view panes vertically.
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, idealHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    // P3: the page behind the grouped cards (white in light mode, as measured).
                    .background(XFinderTokens.Settings.contentBackground)
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, idealHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationViewStyle(.columns)
        .frame(minWidth: 900, maxWidth: .infinity, minHeight: 600, maxHeight: .infinity)
        .environment(appState)
        // Đổi ngôn ngữ → đổi id → SwiftUI dựng lại toàn bộ cây (sidebar +
        // detail) để mọi chuỗi `L10n.t(...)` được đánh giá lại.
        .id(l10n.language.rawValue)
    }
}

/// Unified Full Settings inside Dynamic Island — Refactoring UI Constraint Brief:
/// - Primary content: Active Settings detail page (`DetailHostView`) on `#09090B` Obsidian canvas with `#141418` cards.
/// - Secondary content: `216pt` Obsidian Sidebar rail (`#0E0E11`) with instant bilingual search, collapsible groups
///   (`NOTCH` surfaced first), 20×20 colored SF Symbol tiles, and `Pro / About / Quit` footer.
/// - Hierarchy & Tokens: 2 weights (`medium` / `semibold`), 3 luminance tiers (`0.94 / 0.65 / 0.44`), outer group spacing
///   (`14pt`) > inner row spacing (`2pt`), uppercase tracked section headers (`10pt`, tracking `0.8`), accent left bar (`§8.2`).
struct NotchUnifiedSettingsView: View {
    @State private var appState = AppState.shared
    @State private var clipboardManager = ClipboardManager.shared
    @State private var systemMonitorManager = SystemMonitorManager.shared
    @State private var l10n = L10n.shared
    @ObservedObject private var permissionManager = PermissionManager.shared
    @Environment(\.notchAccent) private var accent

    @State private var query = ""
    @AppStorage("notch.settings.collapsedGroups.v1") private var collapsedRaw = "FINDER & TÌM KIẾM"
    @State private var cachedGroups: [(header: String, items: [SidebarDestination])] = []
    @State private var cachedShowsPro = true
    @State private var cachedShowsAbout = true
    @FocusState private var searchFocused: Bool

    private static let sidebarBg = Color(red: 0.055, green: 0.055, blue: 0.067) // #0E0E11
    private static let canvasBg = Color(red: 0.035, green: 0.035, blue: 0.043)  // #09090B

    /// Surfaces `NOTCH` first inside Dynamic Island Settings while preserving every Full Settings group.
    private static var orderedGroups: [(header: String, items: [SidebarDestination])] {
        let all = SidebarDestination.groups
        let notchFirst = all.filter { $0.header == "NOTCH" }
        let rest = all.filter { $0.header != "NOTCH" }
        return notchFirst + rest
    }

    private var collapsedHeaders: Set<String> {
        MenubarPanelRules.parseCollapsedHeaders(collapsedRaw)
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func rebuildFilterCache() {
        cachedGroups = SidebarSearch.filter(Self.orderedGroups, query: query) { header, dest in
            [dest.titleKey, L10n.english(dest.titleKey), header, L10n.english(header), dest.rawValue]
                + dest.searchAlsoKeys.flatMap { [$0, L10n.english($0)] }
                + SettingsSearchIndex.keywords(for: dest)
        }
        cachedShowsPro = SidebarSearch.matches(
            query: query,
            texts: [SidebarDestination.pro.titleKey, L10n.english(SidebarDestination.pro.titleKey), SidebarDestination.pro.rawValue]
                + SettingsSearchIndex.keywords(for: .pro)
        )
        cachedShowsAbout = SidebarSearch.matches(
            query: query,
            texts: [SidebarDestination.about.titleKey, L10n.english(SidebarDestination.about.titleKey), SidebarDestination.about.rawValue]
                + SettingsSearchIndex.keywords(for: .about)
        )
    }

    private func toggleSection(_ header: String) {
        var next = collapsedHeaders
        if next.contains(header) { next.remove(header) } else { next.insert(header) }
        collapsedRaw = MenubarPanelRules.encodeCollapsedHeaders(next)
    }

    private func matchHint(for dest: SidebarDestination) -> String? {
        guard isSearching else { return nil }
        return SettingsSearchIndex.firstMatchedKeyword(for: dest, query: query)
    }

    var body: some View {
        HStack(spacing: 0) {
            obsidianSidebar
                .frame(width: 216)
                .frame(maxHeight: .infinity)
                .background(Self.sidebarBg)

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(width: 1)

            VStack(spacing: 0) {
                if !permissionManager.isAccessibilityGranted {
                    accessibilityBanner
                    Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)
                }

                DetailHostView(selection: appState.selection)
                    .environment(clipboardManager)
                    .environment(systemMonitorManager)
                    .environment(appState)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    .background(Self.canvasBg)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
        .environment(\.colorScheme, .dark)
        .id(l10n.language.rawValue)
        .onAppear {
            PermissionManager.shared.updateStatuses()
            rebuildFilterCache()
        }
        .onChange(of: query) { rebuildFilterCache() }
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.system(size: 11.5))
            Text(L10n.t("XFinder cần quyền Trợ năng để nhận cử chỉ"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(L10n.t("Mở Cài đặt")) {
                PermissionManager.shared.openAccessibilitySettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    private var obsidianSidebar: some View {
        VStack(spacing: 0) {
            // Search box (§6.1.3 inset dark well)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.44))
                TextField(L10n.t("Tìm trang"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.92))
                    .focused($searchFocused)
                    .onTapGesture { NotchSurfaceController.shared.ensurePanelKeyForKeyboard() }
                    .onSubmit {
                        if let first = cachedGroups.first?.items.first {
                            appState.selectDestination(first)
                        } else if cachedShowsAbout {
                            appState.selectDestination(.about)
                        }
                    }
                    .onExitCommand { query = "" }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("Xoá tìm kiếm"))
                    .accessibilityLabel(L10n.t("Xoá tìm kiếm"))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.white.opacity(0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(searchFocused ? accent.opacity(0.65) : Color.white.opacity(0.09), lineWidth: 0.75)
                    )
            )
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Grouped navigation list (§3.6 outer 14pt > inner 2pt)
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(cachedGroups, id: \.header) { group in
                        let isCollapsed = !isSearching && collapsedHeaders.contains(group.header)
                        VStack(alignment: .leading, spacing: 2) {
                            Button { toggleSection(group.header) } label: {
                                HStack(spacing: 4) {
                                    Text(L10n.t(group.header))
                                        .font(.system(size: 10, weight: .semibold))
                                        .tracking(0.8)
                                        .foregroundStyle(.white.opacity(0.42))
                                    Spacer(minLength: 0)
                                    if !isSearching {
                                        if isCollapsed {
                                            Text("\(group.items.count)")
                                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundStyle(.white.opacity(0.36))
                                        }
                                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.36))
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if !isCollapsed {
                                ForEach(group.items, id: \.self) { dest in
                                    sidebarItemRow(dest)
                                }
                            }
                        }
                    }

                    if cachedGroups.isEmpty && !cachedShowsPro && !cachedShowsAbout {
                        VStack(spacing: 6) {
                            Text(L10n.t("Không có trang nào khớp."))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.white.opacity(0.55))
                            Button(L10n.t("Xoá tìm kiếm")) { query = "" }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }

            Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)

            // Compact footer: Pro · About · Quit (tertiary destructive §2.8.1)
            VStack(alignment: .leading, spacing: 2) {
                if cachedShowsPro {
                    sidebarItemRow(.pro)
                }
                if cachedShowsAbout {
                    sidebarItemRow(.about)
                }
                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "power")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.48))
                            .frame(width: 20, height: 20)
                        Text(L10n.t("Thoát XFinder"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.62))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private func sidebarItemRow(_ dest: SidebarDestination) -> some View {
        let selected = appState.selection == dest
        let hint = matchHint(for: dest)
        return Button {
            appState.selectDestination(dest)
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(dest.tile.color.gradient)
                    .frame(width: 20, height: 20)
                    .overlay {
                        Image(systemName: dest.icon)
                            .resizable()
                            .scaledToFit()
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: 11.5, maxHeight: 11.5)
                    }
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 0.5) {
                    Text(dest.titleVI)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .white.opacity(0.96) : .white.opacity(0.76))
                        .lineLimit(1)
                    if let hint, !hint.isEmpty {
                        Text(hint)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.white.opacity(0.11) : Color.clear)
            )
            .overlay(alignment: .leading) {
                if selected {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(accent)
                        .frame(width: 2.5, height: 14)
                        .padding(.leading, 1.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct DetailHostView: View {
    let selection: SidebarDestination
    @Environment(ClipboardManager.self) var clipboardManager
    @Environment(SystemMonitorManager.self) var systemMonitorManager

    var body: some View {
        // A row with tabs (SidebarDestination.tabGroups) shows its pages inside one header + picker.
        if selection.tabGroup != nil {
            TabbedPage(row: selection) { tab in page(for: tab) }
        } else {
            page(for: selection)
        }
    }

    @ViewBuilder
    private func page(for destination: SidebarDestination) -> some View {
        Group {
            switch destination {
            case .settingsClipboard:
                SettingsDetailView(destination: .settingsClipboard)
            case .clipboard:
                ClipboardLibraryView()
            case .features:
                FeaturesHubView()
            case .notes:
                NotesDetailView()
            case .windowPreview:
                WindowPreviewDetailView()
            case .snapZones:
                SnapZonesDetailView()
            case .mouseGestures:
                MouseGesturesDetailView()
            case .menuIcons:
                MenuIconsDetailView()
            case .finderActions:
                FinderActionsDetailView()
            case .finderKeyboard:
                FinderKeyboardDetailView()
            case .duplicateFinder:
                DuplicateFinderDetailView()
            case .folderLock:
                FolderLockDetailView()
            case .deviceHub:
                DeviceHubDetailView()
            case .sync:
                FolderSyncDetailView()
            case .remoteConnect:
                RemoteConnectDetailView()
            case .quickShare:
                QuickShareDetailView()
            case .finderSearch:
                FinderSearchDetailView()
            case .fileBrowser:
                FileBrowserDetailView()
            case .aiSearch:
                AiSearchDetailView()
            case .batchRename:
                BatchRenameDetailView()
            case .junkCleanup:
                JunkCleanupDetailView()
            case .uninstaller:
                UninstallDetailView()
            case .appQuit:
                AppQuitDetailView()
            case .actionHistory:
                ActionHistoryDetailView()
            case .dropTray:
                DropTrayDetailView()
            case .notchInterface:
                NotchInterfaceDetailView()
            case .media:
                MediaDetailView()
            case .aiAgents:
                AIAgentsDetailView()
            case .stocks:
                NotchInterfaceDetailView(toolPage: .stocks)
            case .websiteAnalytics:
                WebsiteAnalyticsSettingsPage()
            case .revenue:
                NotchInterfaceDetailView(toolPage: .revenue)
            case .calendar:
                CalendarSettingsDetailView()
            case .liveActivities:
                LiveActivitiesDetailView()
            case .shortcuts:
                ShortcutsDetailView()
            case .quickLookPage:
                QuickLookDetailView()
            case .mediaCompat:
                MediaCompatDetailView()
            case .finderUtils:
                FinderUtilsDetailView()
            case .dashboard:
                DashboardDetailView()
                    .environment(systemMonitorManager)
                    .environment(clipboardManager)
            case .system:
                SystemDetailView()
                    .environment(systemMonitorManager)
            case .network:
                NetworkDetailView()
                    .environment(systemMonitorManager)
            case .storage:
                StorageDetailView()
            case .pin:
                PinDetailView()
                    .environment(systemMonitorManager)
            case .voiceTyping:
                VoiceDetailView()
            case .smartSelect:
                SmartSelectDetailView()
            case .capture:
                CaptureDetailView()
            case .ports:
                PortsDetailView()
            case .alerts:
                AlertsDetailView()
            case .compress:
                CompressDetailView()
            case .pdfTools:
                PdfToolsDetailView()
            case .pro:
                ProDetailView()
            case .about:
                AboutView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                PlaceholderDetailView(destination: destination)
            }
        }
    }
}
