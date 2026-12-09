import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Dynamic Island Obsidian Home ("Tổng quan") — Horizontal Card Rail with `Edit Mode` (`1..N` emerald badges,
/// horizontal drag-and-drop reordering, mouse-wheel scrolling) hosting the 10 Dynamic Notch core cards PLUS
/// every existing XFinder module converted into a toggleable, live Dashboard Card.
struct NotchHomePage: View {
    var model: NotchSurfaceModel
    var excludedQuickDestinationID: NotchDestinationID? = nil

    @Environment(\.notchAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draggedCard: NotchDashboardCardID?
    @State private var addingTodoInline = false
    @State private var inlineTodoDraft = ""
    @State private var scratchpad = NotchScratchpadStore.shared

    private static let cardDragType = UTType(importedAs: "com.xfinder.app.dashboard-card")
    private static let cardBG = Color(red: 0.082, green: 0.082, blue: 0.094)       // #151518
    private static let cardBorder = Color.white.opacity(0.08)
    private static let emerald = Color(red: 0.133, green: 0.773, blue: 0.369)      // #22C55E
    private static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)        // #F59E0B
    private static let coral = Color(red: 0.937, green: 0.267, blue: 0.267)        // #EF4444
    private static let cardHeight: CGFloat = 142

    private var visibleCards: [NotchDashboardCardID] {
        model.dashboardLayout.visibleCards
    }

    var body: some View {
        Group {
            if visibleCards.isEmpty {
                emptyDashboardState
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(Array(visibleCards.enumerated()), id: \.element) { index, cardID in
                            dashboardCardShell(cardID, index: index)
                                .onDrag {
                                    guard model.isEditingDashboard else { return NSItemProvider() }
                                    draggedCard = cardID
                                    return NSItemProvider(item: cardID.rawValue as NSString, typeIdentifier: Self.cardDragType.identifier)
                                }
                                .onDrop(of: [Self.cardDragType], delegate: DashboardCardDropDelegate(
                                    target: cardID,
                                    dragged: $draggedCard,
                                    isEditing: model.isEditingDashboard
                                ))
                        }
                    }
                    .padding(.vertical, 2)
                    .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: visibleCards)
                }
                .background(HorizontalWheelScrollForwarder())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: Self.cardHeight + 6, alignment: .top)
    }

    // MARK: - Empty Dashboard State

    private var emptyDashboardState: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Self.emerald)
            Text(L10n.t("Chưa bật thẻ nào trên Dashboard"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            Text(L10n.t("Mở Cài đặt để chọn các thẻ hiển thị trên Dynamic Island."))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.58))
            HStack(spacing: 8) {
                Button(L10n.t("Khôi phục mặc định")) {
                    NotchSurfaceController.shared.resetDashboardLayout()
                }
                .buttonStyle(NotchPillButtonStyle(primary: true))
                Button(L10n.t("Cài đặt")) {
                    NotchSurfaceController.shared.openInlineNotchSettings()
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Card Shell + Edit Mode Overlay

    private func cardWidth(for id: NotchDashboardCardID) -> CGFloat {
        switch id {
        case .music: return 226
        case .timer, .aiApps, .favoriteApps: return 208
        case .projects, .todos, .personalNote, .quotes: return 212
        case .profilePhoto: return 146
        default: return 184
        }
    }

    private func dashboardCardShell(_ id: NotchDashboardCardID, index: Int) -> some View {
        let editing = model.isEditingDashboard
        let isDraggingThis = draggedCard == id
        let isQuote = (id == .quotes)

        return ZStack(alignment: .topTrailing) {
            cardContent(for: id)
                .padding(11)
                .frame(width: cardWidth(for: id), height: Self.cardHeight, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(isQuote
                              ? Color(red: 0.063, green: 0.725, blue: 0.506).opacity(0.08)
                              : Self.cardBG)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(
                            editing ? Self.emerald.opacity(0.45) : (isQuote ? Self.emerald.opacity(0.22) : Self.cardBorder),
                            lineWidth: editing ? 1 : 0.75
                        )
                )
                .opacity(isDraggingThis ? 0.55 : 1.0)
                .allowsHitTesting(!editing)

            if editing {
                // Emerald circular numbered order badge (1..N)
                Text("\(index + 1)")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.black)
                    .frame(width: 21, height: 21)
                    .background(Circle().fill(Self.emerald))
                    .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
                    .padding(7)

                // Precision reorder & hide micro-bar in Edit Mode
                VStack {
                    Spacer()
                    HStack(spacing: 4) {
                        Button {
                            NotchSurfaceController.shared.moveDashboardCardVisible(id, by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9.5, weight: .bold))
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.black.opacity(0.75)))
                        }
                        .buttonStyle(.plain)
                        .disabled(index == 0)
                        .opacity(index == 0 ? 0.35 : 1)

                        Button {
                            NotchSurfaceController.shared.moveDashboardCardVisible(id, by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .bold))
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.black.opacity(0.75)))
                        }
                        .buttonStyle(.plain)
                        .disabled(index == visibleCards.count - 1)
                        .opacity(index == visibleCards.count - 1 ? 0.35 : 1)

                        Spacer()

                        Button {
                            NotchSurfaceController.shared.toggleDashboardCard(id)
                        } label: {
                            Image(systemName: "eye.slash")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 22, height: 20)
                                .background(Capsule().fill(Color.black.opacity(0.75)))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Ẩn thẻ này"))
                    }
                    .padding(7)
                }
                .frame(width: cardWidth(for: id), height: Self.cardHeight)
            }
        }
    }

    // MARK: - Card Router

    @ViewBuilder
    private func cardContent(for id: NotchDashboardCardID) -> some View {
        switch id {
        case .music: musicCard
        case .timer: focusTimerCard
        case .aiApps: aiAppsCard
        case .favoriteApps: favoriteAppsCard
        case .projects: projectsCard
        case .todos: todosCard
        case .personalNote: personalNoteCard
        case .quotes: quoteCard
        case .profilePhoto: profilePhotoCard
        default: moduleGlanceCard(for: id)
        }
    }

    // MARK: - 1. Music Player Card

    private var musicCard: some View {
        let np = model.nowPlaying
        let playing = np?.playing == true
        let title = (np?.headline.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? L10n.t("Chưa có nhạc đang phát")
        let artist = (np?.subline.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (model.nowPlayingAppName ?? L10n.t("Mở Spotify hoặc Apple Music"))
        let progress: Double = {
            guard let dur = np?.duration, dur > 0, let pos = model.nowPlayingPosition ?? np?.elapsed else { return 0 }
            return min(1, max(0, pos / dur))
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let art = model.nowPlayingArtwork {
                            Image(nsImage: art)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .overlay {
                                    Image(systemName: "music.note")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                        }
                    }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                    if let appIcon = model.nowPlayingAppIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .frame(width: 15, height: 15)
                            .clipShape(Circle())
                            .offset(x: 2, y: 2)
                    }
                }
                .onTapGesture { NotchSurfaceController.shared.selectDestination(.nowPlaying) }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(artist)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.56))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { NotchSurfaceController.shared.selectDestination(.nowPlaying) }
            }

            Spacer(minLength: 0)

            HStack(spacing: 14) {
                Spacer(minLength: 0)
                Button {
                    NotchSurfaceController.shared.nowPlayingCommand(.previousTrack)
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.76))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)

                Button {
                    NotchSurfaceController.shared.nowPlayingCommand(.togglePlayPause)
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.black)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white))
                }
                .buttonStyle(.plain)

                Button {
                    NotchSurfaceController.shared.nowPlayingCommand(.nextTrack)
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.76))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }

            // Thin live progress bar along bottom edge
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(playing ? Self.emerald : Color.white.opacity(0.45))
                        .frame(width: max(0, geo.size.width * progress))
                }
            }
            .frame(height: 3)
        }
    }

    // MARK: - 2. Focus Timer Card

    private var focusTimerCard: some View {
        let pomo = model.pomodoro
        let now = model.timerNow
        let running = pomo.isRunning
        let paused = pomo.isPaused
        let label = pomo.label(at: now)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: pomo.phase.symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(running ? Self.amber : Self.coral)
                Text(L10n.t("Đồng hồ tập trung"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                Spacer()
                Button {
                    NotchSurfaceController.shared.selectDestination(.timer)
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            }

            HStack(alignment: .center, spacing: 8) {
                Text(label)
                    .font(.system(size: 26, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(running ? Self.amber : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Spacer(minLength: 0)

                HStack(spacing: 5) {
                    Button {
                        if running {
                            NotchSurfaceController.shared.pausePomodoro()
                        } else if paused {
                            NotchSurfaceController.shared.resumePomodoro()
                        } else {
                            NotchSurfaceController.shared.startPomodoro()
                        }
                    } label: {
                        Image(systemName: running ? "pause.fill" : "play.fill")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(running ? Self.coral : Self.emerald))
                    }
                    .buttonStyle(.plain)

                    Button {
                        NotchSurfaceController.shared.resetPomodoro()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)

            // Segmented mode bar: Focus | Short | Long
            HStack(spacing: 3) {
                pomodoroPhasePill(.focus, titleKey: "Tập trung")
                pomodoroPhasePill(.shortBreak, titleKey: "Nghỉ ngắn")
                pomodoroPhasePill(.longBreak, titleKey: "Nghỉ dài")
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
        }
    }

    private func pomodoroPhasePill(_ phase: NotchPomodoro.Phase, titleKey: String) -> some View {
        let active = model.pomodoro.phase == phase
        return Button {
            NotchSurfaceController.shared.selectPomodoroPhase(phase)
        } label: {
            Text(L10n.t(titleKey))
                .font(.system(size: 9.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.52))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? Color.white.opacity(0.14) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. AI Apps & Live Sessions Card (2×2 + Gauge -> Usage)

    private var aiAppsCard: some View {
        let installed = detectedAIApps
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text("AI")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)
                if model.agentCount > 0 {
                    Text("\(model.agentCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Self.emerald))
                }
                Spacer()
                Button {
                    NotchSurfaceController.shared.selectDestination(.agents)
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(L10n.t("Agent AI"))

                Button {
                    NotchSurfaceController.shared.selectDestination(.aiUsage)
                } label: {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Self.emerald)
                        .frame(width: 22, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Self.emerald.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Hạn mức AI"))
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                ForEach(installed.prefix(4), id: \.path) { app in
                    Button {
                        NotchSurfaceController.shared.dismiss()
                        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.path), configuration: .init())
                    } label: {
                        HStack(spacing: 5) {
                            Image(nsImage: AppLauncher.shared.cachedIcon(forPath: app.path))
                                .resizable()
                                .frame(width: 16, height: 16)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            Text(app.name)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Circle()
                                .fill(app.isRunning ? Self.emerald : Self.emerald.opacity(0.45))
                                .frame(width: 5, height: 5)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var detectedAIApps: [(name: String, path: String, isRunning: Bool)] {
        let all = AppLauncher.shared.installedAppsSnapshot()
        let aiKeywords = ["antigravity", "claude", "cursor", "chatgpt", "codex", "opencode", "copilot", "lm studio", "ollama", "zed", "windsurf"]
        let matched = all.filter { app in
            let lower = app.name.lowercased()
            return aiKeywords.contains { lower.contains($0) }
        }
        if !matched.isEmpty {
            return matched.sorted { a, b in
                if a.isRunning != b.isRunning { return a.isRunning }
                return a.name < b.name
            }
        }
        return Array(all.prefix(4))
    }

    // MARK: - 4. Favorite Apps Card (2×2 Large Icons + Add)

    private var favoriteAppsCard: some View {
        let apps = resolvedFavoriteApps
        let installed = AppLauncher.shared.installedAppsSnapshot()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(L10n.t("Ứng dụng yêu thích"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                Spacer()
                Menu {
                    ForEach(installed.prefix(24), id: \.path) { app in
                        Button(app.name) {
                            NotchSurfaceController.shared.addDashboardFavoriteApp(path: app.path, name: app.name)
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.t("Thêm ứng dụng"))
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                ForEach(apps.prefix(4)) { fav in
                    Button {
                        NotchSurfaceController.shared.dismiss()
                        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: fav.path), configuration: .init())
                    } label: {
                        HStack(spacing: 6) {
                            Image(nsImage: AppLauncher.shared.cachedIcon(forPath: fav.path))
                                .resizable()
                                .frame(width: 22, height: 22)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            Text(fav.name)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(L10n.t("Xoá")) {
                            NotchSurfaceController.shared.removeDashboardFavoriteApp(path: fav.path)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var resolvedFavoriteApps: [NotchDashboardFavoriteApp] {
        if !model.dashboardFavoriteApps.isEmpty {
            return model.dashboardFavoriteApps
        }
        let defaults = ["Safari", "Visual Studio Code", "Antigravity", "Terminal", "iTerm", "Notes", "Spotify", "Chrome", "Arc"]
        let all = AppLauncher.shared.installedAppsSnapshot()
        var seeded: [NotchDashboardFavoriteApp] = []
        for want in defaults {
            if let hit = all.first(where: { $0.name.localizedCaseInsensitiveContains(want) }),
               !seeded.contains(where: { $0.path == hit.path }) {
                seeded.append(NotchDashboardFavoriteApp(name: hit.name, path: hit.path))
            }
            if seeded.count >= 4 { break }
        }
        return seeded
    }

    // MARK: - 5. Projects Card

    private var projectsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Self.amber)
                Text(L10n.t("Thư mục dự án"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                Spacer()
                Button {
                    NotchSurfaceController.shared.addDashboardProjectViaPanel()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Thêm thư mục…"))
            }

            if model.dashboardProjects.isEmpty {
                Spacer(minLength: 0)
                Button {
                    NotchSurfaceController.shared.addDashboardProjectViaPanel()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.5))
                        Text(L10n.t("Ghim thư mục dự án"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    )
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(model.dashboardProjects) { proj in
                            HStack(spacing: 6) {
                                Button {
                                    NotchSurfaceController.shared.openDashboardProject(proj)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Self.amber.opacity(0.9))
                                        Text(proj.name)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.9))
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    NotchSurfaceController.shared.removeDashboardProject(proj.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.38))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4.5)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.05)))
                        }
                    }
                }
            }
        }
    }

    // MARK: - 6. Tasks / Todos Card

    private var todosCard: some View {
        let todosModel = model.todos
        let items = todosModel?.items ?? []

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "checklist")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Self.emerald)
                Text(L10n.t("Việc cần làm"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                Spacer()
                Button {
                    addingTodoInline.toggle()
                    if addingTodoInline {
                        NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                    }
                } label: {
                    Image(systemName: addingTodoInline ? "xmark" : "plus")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }

            if addingTodoInline {
                TextField(L10n.t("Việc mới…"), text: $inlineTodoDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.09)))
                    .onSubmit {
                        let text = inlineTodoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            _ = todosModel?.addItem(title: text, clearDraft: false)
                        }
                        inlineTodoDraft = ""
                        addingTodoInline = false
                    }
            }

            if items.isEmpty {
                Spacer(minLength: 0)
                Button {
                    NotchSurfaceController.shared.selectDestination(.todos)
                } label: {
                    Text(L10n.t("Chưa có công việc — bấm + để thêm"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.46))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(items.prefix(5)) { item in
                            HStack(spacing: 6) {
                                Button {
                                    _ = todosModel?.toggleCompletion(id: item.id)
                                } label: {
                                    Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 12))
                                        .foregroundStyle(item.isCompleted ? Self.emerald : .white.opacity(0.45))
                                }
                                .buttonStyle(.plain)

                                Text(item.title)
                                    .font(.system(size: 11))
                                    .foregroundStyle(item.isCompleted ? .white.opacity(0.42) : .white.opacity(0.9))
                                    .strikethrough(item.isCompleted)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 7. Personal Note Card (Auto-Save via NotchScratchpadStore)

    private var personalNoteCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.75))
                Text(L10n.t("Ghi chú nhanh"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                Spacer()
                Text(L10n.t("Hôm nay"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.white.opacity(0.06)))
            }

            TextEditor(text: Binding(
                get: { scratchpad.text },
                set: { scratchpad.updateText($0) }
            ))
            .scrollContentBackground(.hidden)
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.88))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.04)))
            .onTapGesture {
                NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
            }
        }
    }

    // MARK: - 8. Quote Card (Emerald Wash + Next)

    private var quoteCard: some View {
        let q = NotchDashboardQuotes.quote(at: model.dashboardQuoteIndex)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "quote.opening")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Self.emerald)
                Text(L10n.t("Trích dẫn"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Self.emerald.opacity(0.85))
                Spacer()
            }

            Text("“\(q.text)”")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack {
                Text("— \(q.author)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer()
                Button(L10n.t("Tiếp")) {
                    NotchSurfaceController.shared.nextDashboardQuote()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Self.emerald))
            }
        }
    }

    // MARK: - 9. Profile Photo Card

    private var profilePhotoCard: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1.5))
            Text(NSFullUserName().isEmpty ? "XFinder" : NSFullUserName())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 10. Converted XFinder Module Glance Cards (Zero Features Lost)

    private func moduleGlanceCard(for id: NotchDashboardCardID) -> some View {
        let info = glanceSummary(for: id)
        return Button {
            if let dest = id.notchDestination {
                NotchSurfaceController.shared.selectDestination(dest)
            }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(info.tint.opacity(0.16))
                            .frame(width: 24, height: 24)
                        Image(systemName: id.symbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(info.tint)
                    }
                    Text(L10n.t(id.titleKey))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.64))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }

                Text(info.headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 0)

                HStack(spacing: 4) {
                    Text(info.subline)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func glanceSummary(for id: NotchDashboardCardID) -> (headline: String, subline: String, tint: Color) {
        switch id {
        case .calendar:
            if model.calendarAccess == .granted,
               let next = GlanceRules.upNext(model.calendarEvents, now: model.timerNow) {
                let time = NotchHomeRules.formatEventTime(next.start)
                return (next.title, time, .red)
            }
            return (L10n.t("Không có sự kiện sắp tới"), L10n.t("Mở Lịch"), .red)
        case .files:
            let count = model.itemCount
            let h = count == 0 ? L10n.t("Khay đang trống") : (count == 1 ? L10n.t("1 tệp") : "\(count)\(L10n.t(" tệp"))")
            return (h, L10n.t("Kéo thả tệp vào notch"), Self.emerald)
        case .clipboard:
            let count = ClipboardManager.shared.visibleHistory.count
            return ("\(count) \(L10n.t("mục đã lưu"))", "⇧⌘V", .blue)
        case .aiUsage:
            return (L10n.t("Hạn mức & Token AI"), L10n.t("Xem biểu đồ hạn mức"), .purple)
        case .system:
            let m = SystemMonitorManager.shared.currentMetrics
            return ("CPU \(Int(m.cpuUsage.rounded()))%", "RAM \(m.memoryUsedString)/\(m.memoryTotalString)", .cyan)
        case .audio:
            return (L10n.t("Âm thanh & Thiết bị"), L10n.t("Chỉnh loa / micro nhanh"), .blue)
        case .weather:
            return (L10n.t("Thời tiết hiện tại"), L10n.t("Mở dự báo chi tiết"), .orange)
        case .stocks:
            return (L10n.t("Danh sách theo dõi"), L10n.t("Chứng khoán & Crypto"), Self.emerald)
        case .revenue:
            return (L10n.t("Doanh thu trực tiếp"), "Stripe · Shopify", Self.emerald)
        case .websiteAnalytics:
            return (L10n.t("Lưu lượng truy cập"), L10n.t("Phân tích web"), .indigo)
        case .appUsage:
            return (L10n.t("Thời gian sử dụng"), "Screen Time", .purple)
        case .reminders:
            return (L10n.t("Lời nhắc hôm nay"), L10n.t("Mở Lời nhắc"), .orange)
        case .notes:
            return (L10n.t("Ghi chú XFinder"), L10n.t("Xem và tạo ghi chú"), Self.amber)
        case .links:
            return (L10n.t("Liên kết nhanh"), L10n.t("Mở nhanh trang đã lưu"), .cyan)
        case .emoji:
            return (L10n.t("Emoji & Ký tự"), L10n.t("Chọn và chép nhanh"), Self.amber)
        case .units:
            return (L10n.t("Đổi đơn vị nhanh"), "km · °C · GB · USD", .teal)
        case .capture:
            return (L10n.t("Chụp & chú thích"), L10n.t("Vùng · Cửa sổ · Cuộn · OCR"), .pink)
        case .mirror:
            return (L10n.t("Gương Camera"), L10n.t("Kiểm tra trước cuộc họp"), .mint)
        case .teleprompter:
            return (L10n.t("Máy nhắc chữ"), L10n.t("Đọc kịch bản sát camera"), .indigo)
        case .sounds:
            return (L10n.t("Âm thanh tập trung"), L10n.t("Mưa · Quán cà phê · Sóng"), .teal)
        case .imageConvert:
            return (L10n.t("Đổi định dạng ảnh"), "PNG · JPEG · WebP · HEIC", .pink)
        case .shortcuts:
            return (L10n.t("Phím tắt Apple"), L10n.t("Chạy luồng tự động hoá"), .blue)
        case .localChat:
            return (L10n.t("Trò chuyện AI cục bộ"), "On-device AI", .purple)
        case .message:
            return (L10n.t("Tin nhắn nhanh"), L10n.t("Gửi thông điệp tức thì"), .blue)
        case .feedback:
            return (L10n.t("Góp ý & Chẩn đoán"), L10n.t("Kiểm tra tình trạng XFinder"), .gray)
        default:
            return (L10n.t(id.titleKey), L10n.t("Mở"), accent)
        }
    }
}

// MARK: - Edit Mode Horizontal Drop Delegate

private struct DashboardCardDropDelegate: DropDelegate {
    let target: NotchDashboardCardID
    @Binding var dragged: NotchDashboardCardID?
    let isEditing: Bool

    func dropEntered(info: DropInfo) {
        guard isEditing, let dragged, dragged != target else { return }
        NotchSurfaceController.shared.moveDashboardCard(dragged, to: target)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: isEditing ? .move : .cancel)
    }
}

// MARK: - Mouse Wheel Vertical -> Horizontal Scroll Translator (Native AppKit, 0 Overhead)

private struct HorizontalWheelScrollForwarder: NSViewRepresentable {
    func makeNSView(context: Context) -> WheelForwarderNSView { WheelForwarderNSView() }
    func updateNSView(_ nsView: WheelForwarderNSView, context: Context) {}
    static func dismantleNSView(_ nsView: WheelForwarderNSView, coordinator: ()) {
        nsView.teardownMonitor()
    }

    final class WheelForwarderNSView: NSView {
        private var monitor: Any?

        func teardownMonitor() {
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self, let win = self.window, event.window === win else { return event }
                    let loc = self.convert(event.locationInWindow, from: nil)
                    guard self.bounds.contains(loc) else { return event }
                    // Convert vertical mouse wheel (non-trackpad horizontal) into smooth horizontal rail scroll.
                    if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
                       let scrollView = self.enclosingScrollView {
                        let clip = scrollView.contentView
                        let docW = scrollView.documentView?.bounds.width ?? 0
                        let maxX = max(0, docW - clip.bounds.width)
                        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
                        let nextX = min(maxX, max(0, clip.bounds.origin.x - step))
                        clip.scroll(to: NSPoint(x: nextX, y: clip.bounds.origin.y))
                        scrollView.reflectScrolledClipView(clip)
                        return nil
                    }
                    return event
                }
            } else if window == nil {
                teardownMonitor()
            }
        }
    }
}
