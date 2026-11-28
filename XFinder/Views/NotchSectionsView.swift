import SwiftUI

/// Compact 3-column launcher drawer for secondary Dynamic Island destinations that are NOT already
/// pinned permanently on the bottom Notch bar. All pinning, ordering, and visibility controls live in
/// Notch `Settings → Tabs` so this drawer stays airy, uncluttered, and single-purpose.
struct NotchSectionsView: View {
    var model: NotchSurfaceModel
    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var hoveredID: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.notchAccent) private var accent

    private var gridColumnCount: Int {
        model.preferNarrowExtraModule ? 2 : 3
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 7), count: gridColumnCount)
    }

    private var barDestinations: Set<NotchDestinationID> {
        NotchToolsDirectoryRules.barDestinations(
            isWide: !model.preferNarrowExtraModule,
            catalog: model.tabCatalog,
            availability: model.destinationAvailability,
            pinned: model.pinnedToolIDs,
            wideLimit: model.maxPinnedSlots
        )
    }

    private var snapshot: NotchToolsDirectoryRules.DirectorySnapshot {
        NotchToolsDirectoryRules.directorySnapshot(
            query: query,
            catalog: model.tabCatalog,
            availability: model.destinationAvailability,
            pinned: model.pinnedToolIDs,
            excluding: barDestinations
        )
    }

    var body: some View {
        let snap = snapshot
        let navigable = snap.navigableItems
        let safeIndex = NotchToolsDirectoryRules.clampedSelectionIndex(selectedIndex, count: navigable.count)
        let selectedNavID = navigable.indices.contains(safeIndex) ? navigable[safeIndex].id : nil

        VStack(spacing: 6) {
            searchHeaderBar(navigable: navigable, selectedIndex: safeIndex)

            if snap.isAllHidden {
                allHiddenRecoveryView
            } else if snap.allOpenableOnBar && !snap.isSearching {
                allOnBarEmptyView
            } else if navigable.isEmpty {
                VStack(spacing: 4) {
                    Text(L10n.t("Không có mục nào khớp."))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 8) {
                            if !snap.filteredOpenable.isEmpty {
                                LazyVGrid(columns: gridColumns, spacing: 6) {
                                    ForEach(snap.filteredOpenable) { destination in
                                        let navID = NotchToolsDirectoryRules.NavigableItem
                                            .openable(destination, inPinnedSection: false).id
                                        toolTile(
                                            destination,
                                            navID: navID,
                                            isSelected: navID == selectedNavID
                                        )
                                        .id(navID)
                                    }
                                }
                            }

                            if !snap.unreadyItems.isEmpty {
                                unreadySectionBlock(
                                    entries: snap.unreadyItems,
                                    selectedNavID: selectedNavID
                                )
                            }
                        }
                        .padding(.bottom, 3)
                    }
                    .scrollIndicators(.automatic)
                    .onChange(of: selectedNavID) { _, targetID in
                        guard let targetID else { return }
                        proxy.scrollTo(targetID, anchor: .center)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 140, alignment: .top)
        .onAppear {
            selectedIndex = 0
            searchFocused = true
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onChange(of: navigable.count) { _, newCount in
            selectedIndex = NotchToolsDirectoryRules.clampedSelectionIndex(selectedIndex, count: newCount)
        }
        .onKeyPress(.leftArrow) {
            selectedIndex = NotchToolsDirectoryRules.movedSelectionIndex(selectedIndex, delta: -1, count: navigable.count)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            selectedIndex = NotchToolsDirectoryRules.movedSelectionIndex(selectedIndex, delta: 1, count: navigable.count)
            return .handled
        }
        .onKeyPress(.upArrow) {
            selectedIndex = NotchToolsDirectoryRules.movedSelectionIndex(selectedIndex, delta: -gridColumnCount, count: navigable.count)
            return .handled
        }
        .onKeyPress(.downArrow) {
            selectedIndex = NotchToolsDirectoryRules.movedSelectionIndex(selectedIndex, delta: gridColumnCount, count: navigable.count)
            return .handled
        }
        .onKeyPress(.return) {
            activateSelection(in: navigable, index: safeIndex)
            return .handled
        }
        .onKeyPress(.escape) {
            NotchSurfaceController.shared.closeExtraModule()
            return .handled
        }
    }

    // MARK: - Header Bar (Search + Arrange in Settings + Back)

    private func searchHeaderBar(
        navigable: [NotchToolsDirectoryRules.NavigableItem],
        selectedIndex: Int
    ) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))

                TextField(L10n.t("Tìm kiếm…"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .focused($searchFocused)
                    .onSubmit {
                        activateSelection(in: navigable, index: selectedIndex)
                    }
                    .accessibilityLabel(L10n.t("Tìm kiếm…"))

                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("Đóng"))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.white.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(searchFocused ? accent.opacity(0.55) : Color.white.opacity(0.09), lineWidth: 0.75)
                    )
            )

            Button {
                NotchSurfaceController.shared.openInlineNotchSettings()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 10, weight: .semibold))
                    Text(L10n.t("Sắp xếp"))
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("Sắp xếp trang"))
            .accessibilityLabel(L10n.t("Sắp xếp trang"))

            Button {
                NotchSurfaceController.shared.closeExtraModule()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(L10n.t("Quay lại"))
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.82))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("Quay lại"))
            .accessibilityLabel(L10n.t("Quay lại"))
        }
    }

    // MARK: - Grid Tiles

    private func toolTile(
        _ id: NotchDestinationID,
        navID: String,
        isSelected: Bool
    ) -> some View {
        let hovered = hoveredID == navID
        let tint = tileTint(id.destination)

        return Button {
            NotchSurfaceController.shared.selectDestination(id)
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(tint.opacity(0.18))
                        .frame(width: 22, height: 22)
                    Image(systemName: id.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                }

                Text(L10n.t(id.titleKey))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 2)

                if let sub = liveBadge(for: id.destination) {
                    Text(sub)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(badgeColor(for: id.destination))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.20) : Color.white.opacity(hovered ? 0.11 : 0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? accent.opacity(0.65) : Color.white.opacity(hovered ? 0.18 : 0.07),
                        lineWidth: isSelected ? 1 : 0.5
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            hoveredID = over ? navID : (hoveredID == navID ? nil : hoveredID)
        }
        .help(L10n.t(id.titleKey))
        .accessibilityLabel(L10n.t(id.titleKey))
    }

    private func unreadySectionBlock(
        entries: [NotchToolsDirectoryRules.UnreadyEntry],
        selectedNavID: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.t("Cần bật trong Cài đặt"))
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.orange.opacity(0.8))
                .textCase(.uppercase)
                .padding(.horizontal, 2)

            LazyVGrid(columns: gridColumns, spacing: 6) {
                ForEach(entries) { entry in
                    let navID = NotchToolsDirectoryRules.NavigableItem.unready(entry).id
                    unreadyTile(entry, navID: navID, isSelected: navID == selectedNavID)
                        .id(navID)
                }
            }
        }
    }

    private func unreadyTile(
        _ entry: NotchToolsDirectoryRules.UnreadyEntry,
        navID: String,
        isSelected: Bool
    ) -> some View {
        let hovered = hoveredID == navID

        return Button {
            openSettings(for: entry)
        } label: {
            HStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                        .frame(width: 22, height: 22)
                    Image(systemName: entry.id.symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }

                Text(L10n.t(entry.id.titleKey))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 2)

                Circle()
                    .fill(Color.orange.opacity(0.85))
                    .frame(width: 5, height: 5)
            }
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.18) : Color.white.opacity(hovered ? 0.09 : 0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? accent.opacity(0.55) : Color.white.opacity(hovered ? 0.16 : 0.06),
                        lineWidth: isSelected ? 1 : 0.5
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            hoveredID = over ? navID : (hoveredID == navID ? nil : hoveredID)
        }
        .help("\(L10n.t(entry.id.titleKey)) — \(L10n.t(entry.statusTitleKey))")
        .accessibilityLabel(L10n.t(entry.id.titleKey))
    }

    // MARK: - Empty / Recovery States

    private var allOnBarEmptyView: some View {
        VStack(spacing: 7) {
            Text(L10n.t("Tất cả mục đang bật đã hiển thị trên thanh."))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
            Button {
                NotchSurfaceController.shared.openInlineNotchSettings()
            } label: {
                Label(L10n.t("Sắp xếp trang"), systemImage: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("Sắp xếp trang"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var allHiddenRecoveryView: some View {
        VStack(spacing: 8) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(accent)
            Text(L10n.t("Tất cả mục Dynamic Island đang ẩn"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            Button {
                NotchSurfaceController.shared.openInlineNotchSettings()
            } label: {
                Label(L10n.t("Mở Cài đặt Dynamic Island"), systemImage: "gearshape.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(accent))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("Mở Cài đặt Dynamic Island"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions & Visual Helpers

    private func activateSelection(
        in navigable: [NotchToolsDirectoryRules.NavigableItem],
        index: Int
    ) {
        guard navigable.indices.contains(index) else { return }
        switch navigable[index] {
        case .openable(let id, _):
            NotchSurfaceController.shared.selectDestination(id)
        case .unready(let entry):
            openSettings(for: entry)
        }
    }

    private func openSettings(for entry: NotchToolsDirectoryRules.UnreadyEntry) {
        if let raw = entry.settingsTarget, let dest = SidebarDestination(rawValue: raw) {
            NotchSurfaceController.shared.dismiss()
            AppState.shared.navigate(to: dest)
        } else {
            NotchSurfaceController.shared.openInlineNotchSettings()
        }
    }

    private func liveBadge(for dest: NotchGalleryDestination) -> String? {
        switch dest {
        case .page(.files):
            return model.itemCount > 0 ? "\(model.itemCount)" : nil
        case .page(.nowPlaying):
            return model.nowPlaying?.playing == true ? "●" : nil
        case .page(.agents):
            if model.agentsNeedingYou > 0 { return "\(model.agentsNeedingYou)" }
            return model.agentCount > 0 ? "\(model.agentCount)" : nil
        case .page(.timer):
            return model.timerText
        default:
            return nil
        }
    }

    private func badgeColor(for dest: NotchGalleryDestination) -> Color {
        switch dest {
        case .page(.agents) where model.agentsNeedingYou > 0: return .orange
        case .page(.timer): return .orange
        case .page(.nowPlaying): return .green.opacity(0.9)
        default: return .white.opacity(0.55)
        }
    }

    private func tileTint(_ dest: NotchGalleryDestination) -> Color {
        switch dest {
        case .page(.files): return .mint
        case .page(.clipboard): return .green
        case .page(.nowPlaying): return .pink
        case .page(.agents): return .purple
        case .page(.calendar): return .red
        case .page(.timer): return .orange
        case .page(.aiUsage): return .indigo
        case .extra(.home): return .blue
        case .extra(.system), .extra(.sections), .extra(.settings): return .cyan
        case .extra(.audio): return .blue
        case .extra(.reminders): return .orange
        case .extra(.weather): return .teal
        case .extra(.stocks): return .green
        case .extra(.revenue): return .mint
        case .extra(.websiteAnalytics): return .cyan
        case .extra(.mirror): return .teal
        case .extra(.teleprompter): return .orange
        case .extra(.notes): return .yellow
        case .extra(.capture): return .indigo
        case .extra(.units): return .teal
        case .extra(.scratchpad): return .yellow
        case .extra(.emoji): return .pink
        case .extra(.fileBrowser): return .blue
        case .extra(.links): return .cyan
        case .extra(.imageConvert): return .purple
        case .extra(.sounds): return .teal
        case .extra(.todos): return .green
        case .extra(.shortcuts): return .purple
        case .extra(.appUsage): return .indigo
        case .extra(.localChat): return .blue
        case .extra(.message): return .mint
        case .extra(.feedback): return .pink
        }
    }
}
