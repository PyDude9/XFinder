import SwiftUI
import AppKit

/// BuildNotch-grade Dynamic Island Home ("Tổng quan") — Horizontal Card Rail (`208 pt` tall cards)
/// featuring:
/// - True 120Hz direct `DragGesture` horizontal card reordering in `Edit Mode` (emerald `1..N` badges, zero overlapping arrows).
/// - All 7 Focus Timer themes (`Clean`, `Pixel dusk`, `Dots`, `Retro clock`, `Zen`, `Cyber HUD`, `Focus terminal`)
///   plus downward drag-to-detach (`FloatingTimerPanel`) and re-docking.
/// - Live 7×18 GitHub Contribution Heatmap, Top/Middle/Bottom aligned Music Player, 2×2 AI Apps + Usage Gauge,
///   2×2 Favorite Apps, Projects + Project Tasks, Personal Note, Emerald Quote, Profile Photo,
///   AND all 24 existing XFinder modules converted into toggleable Dashboard Cards.
struct NotchHomePage: View {
    var model: NotchSurfaceModel
    var excludedQuickDestinationID: NotchDestinationID? = nil

    @Environment(\.notchAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Direct 120Hz free horizontal drag-to-reorder state (never uses NSDraggingSession inside NSPanel)
    @State private var draggingCard: NotchDashboardCardID? = nil
    @State private var dragTranslationX: CGFloat = 0
    @State private var dragSwapShiftX: CGFloat = 0
    @State private var hoveredCard: NotchDashboardCardID? = nil

    // Inline task & project title editing
    @State private var addingTodoInline = false
    @State private var inlineTodoDraft = ""
    @State private var taskBoardTitle: String = UserDefaults.standard.string(forKey: "notch.dashboard.taskBoardTitle.v1") ?? "Portfolio"
    @State private var editingTaskBoardTitle = false

    @State private var scratchpad = NotchScratchpadStore.shared

    private static let cardBG = Color(red: 0.075, green: 0.076, blue: 0.088)       // #131316
    private static let cardBorder = Color.white.opacity(0.085)
    private static let emerald = Color(red: 0.133, green: 0.773, blue: 0.369)      // #22C55E
    private static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)        // #F59E0B
    private static let coral = Color(red: 0.937, green: 0.267, blue: 0.267)        // #EF4444
    private static let cardHeight: CGFloat = 208
    private static let cardSpacing: CGFloat = 10

    /// Cards currently rendered on the Home rail (excludes `.timer` while detached into a FloatingTimerPanel).
    private var visibleCards: [NotchDashboardCardID] {
        model.dashboardLayout.visibleCards.filter { id in
            !(id == .timer && model.isTimerDetached)
        }
    }

    var body: some View {
        Group {
            if visibleCards.isEmpty {
                emptyDashboardState
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Self.cardSpacing) {
                        ForEach(Array(visibleCards.enumerated()), id: \.element) { index, cardID in
                            dashboardCardShell(cardID, index: index)
                        }
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 2)
                    .coordinateSpace(name: "dashboardRail")
                    .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.84), value: visibleCards)
                }
                .background(HorizontalWheelScrollForwarder())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: Self.cardHeight + 8, alignment: .top)
        .onChange(of: model.isEditingDashboard) { _, editing in
            if !editing {
                draggingCard = nil
                dragTranslationX = 0
                dragSwapShiftX = 0
            }
        }
    }

    // MARK: - Empty State

    private var emptyDashboardState: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Self.emerald)
            Text(L10n.t("Chưa bật thẻ nào trên Dashboard"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
            Text(L10n.t("Mở Cài đặt để chọn các thẻ hiển thị trên Dynamic Island."))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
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

    // MARK: - Card Geometry & Free Drag-to-Reorder Shell

    private func cardWidth(for id: NotchDashboardCardID) -> CGFloat {
        switch id {
        case .music: return 242
        case .timer: return 194
        case .github: return 214
        case .aiApps, .favoriteApps, .projects: return 200
        case .todos, .personalNote, .quotes: return 204
        case .profilePhoto: return 188
        default: return 190
        }
    }

    private func dashboardCardShell(_ id: NotchDashboardCardID, index: Int) -> some View {
        let editing = model.isEditingDashboard
        let isDraggingThis = (draggingCard == id)
        let isHovered = (hoveredCard == id)
        let width = cardWidth(for: id)
        let usesCustomShell = (id == .timer || id == .music || id == .profilePhoto)
        let isQuote = (id == .quotes)
        let effectiveOffsetX = isDraggingThis ? (dragTranslationX - dragSwapShiftX) : 0

        return ZStack(alignment: .topTrailing) {
            Group {
                if usesCustomShell {
                    cardContent(for: id)
                        .frame(width: width, height: Self.cardHeight)
                } else {
                    cardContent(for: id)
                        .padding(12)
                        .frame(width: width, height: Self.cardHeight, alignment: .topLeading)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isQuote
                                      ? Color(red: 0.063, green: 0.725, blue: 0.506).opacity(0.085)
                                      : Self.cardBG)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    editing
                                        ? (isDraggingThis ? Self.emerald : Self.emerald.opacity(0.45))
                                        : (isQuote ? Self.emerald.opacity(0.22) : Self.cardBorder),
                                    lineWidth: editing ? (isDraggingThis ? 1.5 : 1) : 0.75
                                )
                        )
                }
            }
            .overlay {
                if editing && usesCustomShell {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isDraggingThis ? Self.emerald : Self.emerald.opacity(0.55),
                            lineWidth: isDraggingThis ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                }
            }
            .allowsHitTesting(!editing)

            if editing {
                // Transparent hit layer capturing direct free horizontal DragGesture across the whole card
                Color.clear
                    .frame(width: width, height: Self.cardHeight)
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .gesture(cardReorderGesture(for: id))

                // Emerald numbered order badge (1..N) top-right — matches BuildNotch Spec §3.1.A cleanly
                Text("\(index + 1)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.black)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Self.emerald))
                    .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                    .padding(8)
                    .allowsHitTesting(false)

                // Subtle top-left hide pill (only when hovered in Edit Mode, never overlaps content)
                if isHovered && !isDraggingThis {
                    HStack {
                        Button {
                            NotchSurfaceController.shared.toggleDashboardCard(id)
                        } label: {
                            Image(systemName: "eye.slash.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.88))
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.black.opacity(0.78)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Ẩn thẻ này"))
                        Spacer()
                    }
                    .frame(width: width, alignment: .leading)
                    .padding(8)
                }
            }
        }
        .scaleEffect(isDraggingThis ? 1.03 : 1.0)
        .shadow(color: isDraggingThis ? Color.black.opacity(0.55) : .clear, radius: 12, y: 4)
        .offset(x: effectiveOffsetX)
        .zIndex(isDraggingThis ? 100 : 0)
        .onHover { inside in
            hoveredCard = inside ? id : (hoveredCard == id ? nil : hoveredCard)
        }
    }

    /// Direct 120Hz horizontal DragGesture: swaps cards live across the rail while compensating
    /// `dragSwapShiftX` so the dragged card stays glued under the cursor with zero jump.
    private func cardReorderGesture(for id: NotchDashboardCardID) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("dashboardRail"))
            .onChanged { value in
                guard model.isEditingDashboard else { return }
                if draggingCard == nil {
                    draggingCard = id
                    dragSwapShiftX = 0
                }
                guard draggingCard == id else { return }
                dragTranslationX = value.translation.width

                let currentVisible = visibleCards
                guard let currentIndex = currentVisible.firstIndex(of: id) else { return }
                let relativeX = dragTranslationX - dragSwapShiftX

                if relativeX > 0, currentIndex + 1 < currentVisible.count {
                    let nextID = currentVisible[currentIndex + 1]
                    let stride = cardWidth(for: nextID) + Self.cardSpacing
                    if relativeX > stride * 0.45 {
                        NotchSurfaceController.shared.moveDashboardCard(id, to: nextID)
                        dragSwapShiftX += stride
                    }
                } else if relativeX < 0, currentIndex > 0 {
                    let prevID = currentVisible[currentIndex - 1]
                    let stride = cardWidth(for: prevID) + Self.cardSpacing
                    if relativeX < -stride * 0.45 {
                        NotchSurfaceController.shared.moveDashboardCard(id, to: prevID)
                        dragSwapShiftX -= stride
                    }
                }
            }
            .onEnded { _ in
                withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.85)) {
                    draggingCard = nil
                    dragTranslationX = 0
                    dragSwapShiftX = 0
                }
            }
    }

    // MARK: - Card Router

    @ViewBuilder
    private func cardContent(for id: NotchDashboardCardID) -> some View {
        switch id {
        case .music: musicCard
        case .timer: focusTimerDashboardCard
        case .github: githubActivityCard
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

    // MARK: - 1. Music Player Card (Top / Middle / Bottom Alignment — BuildNotch Spec §3.1.B)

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

        let bar = VStack(spacing: 7) {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let art = model.nowPlayingArtwork {
                            Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .overlay {
                                    Image(systemName: "music.note")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                        }
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if let appIcon = model.nowPlayingAppIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .frame(width: 13, height: 13)
                            .clipShape(Circle())
                            .offset(x: 2, y: 2)
                    }
                }
                .onTapGesture { NotchSurfaceController.shared.selectDestination(.nowPlaying) }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(artist)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.54))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { NotchSurfaceController.shared.selectDestination(.nowPlaying) }

                HStack(spacing: 6) {
                    Button { NotchSurfaceController.shared.nowPlayingCommand(.previousTrack) } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .buttonStyle(.plain)

                    Button { NotchSurfaceController.shared.nowPlayingCommand(.togglePlayPause) } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button { NotchSurfaceController.shared.nowPlayingCommand(.nextTrack) } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .buttonStyle(.plain)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.11))
                    Capsule()
                        .fill(Self.emerald)
                        .frame(width: max(0, geo.size.width * progress))
                }
            }
            .frame(height: 2.5)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Self.cardBG))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Self.cardBorder, lineWidth: 0.75))

        return VStack(spacing: 0) {
            if model.musicCardAlignment == .middle || model.musicCardAlignment == .bottom {
                Spacer(minLength: 0)
            }
            bar
            if model.musicCardAlignment == .top || model.musicCardAlignment == .middle {
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 2. Focus Timer Card (7 Themes + Drag-Down Detach Gesture)

    private var focusTimerDashboardCard: some View {
        FocusTimerCardView(
            model: model,
            theme: model.timerTheme,
            isDetachedWindow: false,
            onDetach: { NotchSurfaceController.shared.detachFocusTimer() },
            onRedock: nil
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onEnded { value in
                    guard !model.isEditingDashboard else { return }
                    if value.translation.height > 72 && abs(value.translation.height) > abs(value.translation.width) {
                        NotchSurfaceController.shared.detachFocusTimer()
                    }
                }
        )
    }

    // MARK: - 3. GitHub Activity Card (7×18 Live Heatmap — BuildNotch Spec §3.1.G)

    private var githubActivityCard: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Spacer(minLength: 0)
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.white.opacity(0.14)))
                Text("GitHub")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
            }

            if let snap = model.githubSnapshot {
                Group {
                    if let img = model.githubAvatarImage {
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Circle()
                            .fill(Color.white.opacity(0.12))
                            .overlay {
                                Text(String(snap.username.prefix(1)).uppercased())
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                    }
                }
                .frame(width: 30, height: 30)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))

                githubHeatmapGrid(weeks: snap.weeks)

                Text("\(snap.totalContributions) \(L10n.t("đóng góp · 18 tuần"))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1)

                Button {
                    NotchSurfaceController.shared.refreshGitHubActivity()
                } label: {
                    Text(model.githubLoading ? L10n.t("Đang tải…") : L10n.t("Làm mới"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
            } else {
                Spacer(minLength: 0)
                githubHeatmapGrid(weeks: nil)
                    .opacity(0.32)
                Spacer(minLength: 0)
                Button {
                    NotchSurfaceController.shared.openInlineNotchSettings(section: "github")
                } label: {
                    Text(model.githubLoading ? L10n.t("Đang kết nối…") : L10n.t("Kết nối GitHub"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func githubHeatmapGrid(weeks: [[NotchGitHubRules.DayCell]]?) -> some View {
        let cols = 18
        let rows = 7
        return HStack(spacing: 2.5) {
            ForEach(0..<cols, id: \.self) { col in
                VStack(spacing: 2.5) {
                    ForEach(0..<rows, id: \.self) { row in
                        let level: Int = {
                            guard let weeks, col < weeks.count, row < weeks[col].count else { return 0 }
                            return weeks[col][row].level
                        }()
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(githubLevelColor(level))
                            .frame(width: 7.5, height: 7.5)
                    }
                }
            }
        }
    }

    private func githubLevelColor(_ level: Int) -> Color {
        switch level {
        case 1: return Color(red: 0.055, green: 0.267, blue: 0.161)
        case 2: return Color(red: 0.000, green: 0.427, blue: 0.196)
        case 3: return Color(red: 0.149, green: 0.651, blue: 0.255)
        case 4: return Color(red: 0.224, green: 0.827, blue: 0.325)
        default: return Color.white.opacity(0.08)
        }
    }

    // MARK: - 4. AI Apps Card (2×2 Large Rounded Tiles + Green Ready Dot + Gauge -> AI Usage)

    private var aiAppsCard: some View {
        let apps = detectedAIApps
        let allInstalled = AppLauncher.shared.installedAppsSnapshot()
        return VStack(spacing: 8) {
            ZStack {
                HStack(spacing: 5) {
                    Text("AI")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    if model.agentsEnabled {
                        let activity = model.agentSummary?.activity
                        let dotTint: Color = {
                            switch activity {
                            case .waiting: return Color(red: 0.961, green: 0.620, blue: 0.043)
                            case .working, .thinking: return Color(red: 0.231, green: 0.510, blue: 0.965)
                            case .yourTurn: return Self.emerald
                            default: return .white.opacity(0.35)
                            }
                        }()
                        Button {
                            NotchSurfaceController.shared.selectPrimaryShellTab(.agents)
                        } label: {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(dotTint)
                                    .frame(width: 5, height: 5)
                                if model.agentCount > 0 {
                                    Text("\(model.agentCount)")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(.white.opacity(0.92))
                                }
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(dotTint.opacity(0.18))
                                    .overlay(Capsule().strokeBorder(dotTint.opacity(0.45), lineWidth: 0.5))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(model.agentSummary.map(AgentWingGlyph.label) ?? L10n.t("Agent AI"))
                    }
                }
                HStack {
                    Spacer()
                    Button {
                        NotchSurfaceController.shared.selectPrimaryShellTab(.aiUsage)
                    } label: {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("Hạn mức AI"))
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(apps.prefix(4), id: \.path) { app in
                    Button {
                        NotchSurfaceController.shared.dismiss()
                        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.path), configuration: .init())
                    } label: {
                        VStack(spacing: 4) {
                            Image(nsImage: AppLauncher.shared.cachedIcon(forPath: app.path))
                                .resizable()
                                .frame(width: 30, height: 30)
                                .padding(7)
                                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.06)))
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))

                            HStack(spacing: 3) {
                                Circle()
                                    .fill(app.isRunning ? Self.emerald : Self.emerald.opacity(0.45))
                                    .frame(width: 4.5, height: 4.5)
                                Text(app.name)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)

            Menu {
                ForEach(allInstalled.prefix(24), id: \.path) { app in
                    Button(app.name) {
                        NotchSurfaceController.shared.addDashboardCustomAIApp(path: app.path, name: app.name)
                    }
                }
            } label: {
                Text("+ \(L10n.t("Thêm"))")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
        }
    }

    private var detectedAIApps: [(name: String, path: String, isRunning: Bool)] {
        let all = AppLauncher.shared.installedAppsSnapshot()
        let runningSet = Set(all.filter(\.isRunning).map(\.path))
        var result: [(name: String, path: String, isRunning: Bool)] = model.dashboardCustomAIApps.map {
            ($0.name, $0.path, runningSet.contains($0.path))
        }
        let aiKeywords = ["antigravity", "claude", "chatgpt", "cursor", "codex", "opencode", "copilot", "lm studio", "ollama", "windsurf"]
        let matched = all.filter { app in
            let lower = app.name.lowercased()
            return aiKeywords.contains { lower.contains($0) }
        }.sorted { a, b in
            if a.isRunning != b.isRunning { return a.isRunning }
            return a.name < b.name
        }
        for app in matched where !result.contains(where: { $0.path == app.path }) {
            result.append((app.name, app.path, app.isRunning))
        }
        if result.isEmpty {
            return Array(all.prefix(4)).map { ($0.name, $0.path, $0.isRunning) }
        }
        return result
    }

    // MARK: - 5. Favorite Apps Card (2×2 Large Centered Icons + "+ Add")

    private var favoriteAppsCard: some View {
        let apps = resolvedFavoriteApps
        let installed = AppLauncher.shared.installedAppsSnapshot()
        return VStack(spacing: 8) {
            Text(L10n.t("Ứng dụng yêu thích"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .center)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(apps.prefix(4)) { fav in
                    Button {
                        NotchSurfaceController.shared.dismiss()
                        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: fav.path), configuration: .init())
                    } label: {
                        VStack(spacing: 4) {
                            Image(nsImage: AppLauncher.shared.cachedIcon(forPath: fav.path))
                                .resizable()
                                .frame(width: 38, height: 38)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            Text(fav.name)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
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

            Menu {
                ForEach(installed.prefix(28), id: \.path) { app in
                    Button(app.name) {
                        NotchSurfaceController.shared.addDashboardFavoriteApp(path: app.path, name: app.name)
                    }
                }
            } label: {
                Text("+ \(L10n.t("Thêm"))")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
        }
    }

    private var resolvedFavoriteApps: [NotchDashboardFavoriteApp] {
        if !model.dashboardFavoriteApps.isEmpty {
            return model.dashboardFavoriteApps
        }
        let defaults = ["Visual Studio Code", "Google Chrome", "Chrome", "Safari", "Spotify", "Discord", "Terminal", "Antigravity"]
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

    // MARK: - 6. Projects Card (Vertical Folder Pills + "+ Add project")

    private var projectsCard: some View {
        VStack(spacing: 8) {
            Text(L10n.t("Thư mục dự án"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .center)

            if model.dashboardProjects.isEmpty {
                Spacer(minLength: 0)
                Text(L10n.t("Ghim thư mục làm việc để mở nhanh bằng 1 cú bấm."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.45))
                    .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(model.dashboardProjects) { proj in
                            HStack(spacing: 7) {
                                Button {
                                    NotchSurfaceController.shared.openDashboardProject(proj)
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Self.amber)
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
                                        .foregroundStyle(.white.opacity(0.32))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5))
                        }
                    }
                }
            }

            Button {
                NotchSurfaceController.shared.addDashboardProjectViaPanel()
            } label: {
                Text("+ \(L10n.t("Thêm dự án"))")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 7. Project Tasks Card (Inline Editable Title + Pills + "+ New task")

    private var todosCard: some View {
        let todosModel = model.todos
        let items = todosModel?.items ?? []

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                if editingTaskBoardTitle {
                    TextField(L10n.t("Tên dự án"), text: $taskBoardTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .onSubmit {
                            editingTaskBoardTitle = false
                            UserDefaults.standard.set(taskBoardTitle, forKey: "notch.dashboard.taskBoardTitle.v1")
                        }
                } else {
                    Text(taskBoardTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .onTapGesture {
                            editingTaskBoardTitle = true
                            NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                        }
                }
                Spacer()
                Button {
                    NotchSurfaceController.shared.selectDestination(.todos)
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 5) {
                Text(L10n.t("Dự án"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.45))
                Text(taskBoardTitle)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white))
                    .lineLimit(1)
                Spacer()
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(items.prefix(8)) { item in
                        HStack(spacing: 7) {
                            Button {
                                _ = todosModel?.toggleCompletion(id: item.id)
                            } label: {
                                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 13))
                                    .foregroundStyle(item.isCompleted ? Self.emerald : .white.opacity(0.42))
                            }
                            .buttonStyle(.plain)

                            Text(item.title)
                                .font(.system(size: 11))
                                .foregroundStyle(item.isCompleted ? .white.opacity(0.42) : .white.opacity(0.9))
                                .strikethrough(item.isCompleted)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                todosModel?.requestDelete(id: item.id)
                                _ = todosModel?.confirmDelete()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.32))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 1.5)
                    }

                    if addingTodoInline {
                        TextField(L10n.t("Việc mới…"), text: $inlineTodoDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
                            .onSubmit {
                                let text = inlineTodoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !text.isEmpty {
                                    _ = todosModel?.addItem(title: text, clearDraft: false)
                                }
                                inlineTodoDraft = ""
                                addingTodoInline = false
                            }
                    } else {
                        Button {
                            addingTodoInline = true
                            NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                        } label: {
                            Text("+ \(L10n.t("Việc mới"))")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.48))
                                .padding(.top, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 8. Personal Note Card (Auto-Save)

    private var personalNoteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Spacer(minLength: 0)
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.7))
                Text(L10n.t("Ghi chú nhanh"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(L10n.t("Hôm nay"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.42))
            }

            ZStack(alignment: .topLeading) {
                if scratchpad.text.isEmpty {
                    Text(L10n.t("Viết ghi chú hoặc kế hoạch hôm nay…"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.32))
                        .padding(.top, 4)
                        .padding(.leading, 4)
                        .allowsHitTesting(false)
                }
                TextEditor(text: Binding(
                    get: { scratchpad.text },
                    set: { scratchpad.updateText($0) }
                ))
                .scrollContentBackground(.hidden)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture {
                    NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                }
            }
        }
    }

    // MARK: - 9. Emerald Quote Card

    private var quoteCard: some View {
        let q = NotchDashboardQuotes.quote(at: model.dashboardQuoteIndex)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "quote.opening")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Self.emerald)
                Text(L10n.t("Trích dẫn"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Self.emerald)
            }

            Spacer(minLength: 0)

            Text(q.text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack {
                Text(q.author)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1)
                Spacer()
                Button {
                    NotchSurfaceController.shared.nextDashboardQuote()
                } label: {
                    Text(L10n.t("Tiếp"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Self.emerald)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 10. Profile Photo Card

    private var profilePhotoCard: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Group {
                if let img = model.profileAvatarImage {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(nsImage: NSApp.applicationIconImage).resizable()
                }
            }
            .frame(width: 126, height: 126)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1.5))
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            NotchSurfaceController.shared.openInlineNotchSettings(section: "profile")
        }
    }

    // MARK: - All 24 Existing XFinder Modules Converted to Live Toggleable Cards

    private func moduleGlanceCard(for id: NotchDashboardCardID) -> some View {
        let meta = moduleSummary(for: id)
        return Button {
            if let dest = id.notchDestination {
                NotchSurfaceController.shared.selectPrimaryShellTab(dest)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: id.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(meta.tint)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(meta.tint.opacity(0.16)))
                    Text(L10n.t(id.titleKey))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                }

                Spacer(minLength: 0)

                Text(meta.headline)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                Text(meta.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(2)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func moduleSummary(for id: NotchDashboardCardID) -> (headline: String, detail: String, tint: Color) {
        switch id {
        case .calendar:
            if let next = model.calendarEvents.first(where: { $0.end > Date() }) {
                let time = next.isAllDay ? L10n.t("Cả ngày") : NotchHomeRules.formatEventTime(next.start)
                return (next.title, time, Self.coral)
            }
            return (L10n.t("Trống lịch"), L10n.t("Không có sự kiện sắp tới"), Self.coral)
        case .files:
            let count = model.itemCount
            return (count > 0 ? "\(count) \(L10n.t("tệp"))" : L10n.t("Khay trống"), L10n.t("Thả tệp để giữ tạm"), .cyan)
        case .clipboard:
            let count = ClipboardManager.shared.visibleHistory.count
            return ("\(count) \(L10n.t("mục"))", "⌘⇧V · \(L10n.t("Dán tức thì"))", .blue)
        case .aiUsage:
            if let pulse = AgentUsageMonitor.shared.snapshot.antigravityPulse,
               let first = pulse.pools.first {
                return ("\(Int(first.tightestRemainingPct.rounded()))% \(L10n.t("còn lại"))", pulse.tierName.isEmpty ? "Antigravity Pulse" : pulse.tierName, .purple)
            }
            return (L10n.t("Hạn mức & Token"), L10n.t("Xem chi tiết hạn mức"), .purple)
        case .system:
            let m = SystemMonitorManager.shared.currentMetrics
            return ("CPU \(Int(m.cpuUsage.rounded()))%", "\(m.memoryUsedString)/\(m.memoryTotalString)", Self.emerald)
        case .audio:
            let vol = Int((VolumeObserver.shared.volume * 100).rounded())
            return ("\(vol)%", L10n.t("Âm lượng & đầu ra"), .blue)
        case .weather:
            if let state = model.weatherViewModel?.state {
                let snap: WeatherSnapshot? = {
                    switch state {
                    case .loaded(let s, _), .refreshing(let s), .offlineWithStale(let s, _), .failedWithStale(let s, _, _): return s
                    default: return nil
                    }
                }()
                if let snap, let first = snap.hourly.first {
                    return ("\(Int(first.temperatureCelsius.rounded()))°C", snap.location.name, .cyan)
                }
            }
            return (L10n.t("Thời tiết"), L10n.t("Bấm để xem dự báo"), .cyan)
        case .stocks:
            if let q = model.stocksViewModel?.selectedQuote, let price = q.price {
                let priceStr = String(format: "%.2f", price)
                let deltaStr: String = {
                    guard let prev = q.previousClose, prev > 0 else { return "" }
                    return String(format: "%+.1f%%", ((price - prev) / prev) * 100)
                }()
                return ("\(q.asset.shortTicker) \(priceStr)", deltaStr, Self.emerald)
            }
            return (L10n.t("Thị trường"), L10n.t("Theo dõi mã cổ phiếu"), Self.emerald)
        case .revenue:
            return (L10n.t("Doanh thu"), "Stripe · Shopify", Self.emerald)
        case .websiteAnalytics:
            return (L10n.t("Phân tích web"), L10n.t("Lượt truy cập trực tuyến"), .indigo)
        case .appUsage:
            return (L10n.t("Thời gian dùng"), L10n.t("Thống kê hôm nay"), .orange)
        case .reminders:
            let open = model.remindersViewModel?.items.filter { !$0.isCompleted }.count ?? 0
            return ("\(open) \(L10n.t("lời nhắc"))", L10n.t("Nhắc việc Apple"), Self.amber)
        case .notes:
            return (L10n.t("Ghi chú"), L10n.t("Mở nhanh ghi chú"), .yellow)
        case .links:
            return (L10n.t("Liên kết nhanh"), L10n.t("Mở nhanh bằng 1 chạm"), .blue)
        case .emoji:
            return ("😀 ✨ 🚀", L10n.t("Chọn nhanh biểu tượng"), .yellow)
        case .units:
            return ("km ↔ mi", L10n.t("Đổi đơn vị & tiền tệ"), .teal)
        case .capture:
            return (L10n.t("Chụp màn hình"), L10n.t("Vùng chọn · Cửa sổ · OCR"), .pink)
        case .mirror:
            return (L10n.t("Gương"), L10n.t("Kiểm tra nhanh camera"), .purple)
        case .teleprompter:
            return (L10n.t("Máy nhắc chữ"), L10n.t("Cuộn chữ sát camera"), .cyan)
        case .sounds:
            return (L10n.t("Âm thanh nền"), L10n.t("Mưa · Quán cà phê · Trắng"), .mint)
        case .imageConvert:
            return ("PNG · WEBP", L10n.t("Thả ảnh để chuyển đổi"), .orange)
        case .shortcuts:
            return (L10n.t("Phím tắt Apple"), L10n.t("Chạy tự động hoá"), .pink)
        case .localChat:
            return (L10n.t("AI cục bộ"), L10n.t("Trò chuyện nhanh ngoại tuyến"), .purple)
        case .message:
            return (L10n.t("Tin nhắn nhanh"), L10n.t("Gửi nhanh nội dung"), .green)
        case .feedback:
            return (L10n.t("Chẩn đoán"), L10n.t("Báo lỗi & kiểm tra"), .gray)
        default:
            return (L10n.t(id.titleKey), "", accent)
        }
    }
}

// MARK: - 7-Theme BuildNotch Focus Timer Card (Shared by Home Rail & Detached FloatingTimerPanel)

struct FocusTimerCardView: View {
    var model: NotchSurfaceModel
    var theme: NotchTimerTheme
    var isDetachedWindow: Bool = false
    var onDetach: (() -> Void)? = nil
    var onRedock: (() -> Void)? = nil

    @State private var hovered = false

    private static let emerald = Color(red: 0.133, green: 0.773, blue: 0.369)
    private static let coral = Color(red: 0.965, green: 0.443, blue: 0.443)   // #F87171
    private static let terminalRed = Color(red: 0.937, green: 0.302, blue: 0.212)

    private var pomo: NotchPomodoro { model.pomodoro }
    private var now: Date { model.timerNow }
    private var running: Bool { pomo.isRunning }
    private var paused: Bool { pomo.isPaused }
    private var timeString: String { pomo.label(at: now) }
    private var progress: Double { pomo.progress(at: now) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                switch theme {
                case .clean: cleanTheme
                case .pixelDusk: pixelDuskTheme
                case .dots: dotsTheme
                case .retroClock: retroClockTheme
                case .zen: zenTheme
                case .cyberHUD: cyberHUDTheme
                case .focusTerminal: focusTerminalTheme
                }
            }

            // Hover-only Detach / Re-dock corner action
            if hovered || isDetachedWindow {
                HStack(spacing: 4) {
                    if isDetachedWindow, let onRedock {
                        Button(action: onRedock) {
                            Image(systemName: "arrow.up.to.line.compact")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(theme == .zen || theme == .focusTerminal || theme == .retroClock ? .black.opacity(0.65) : .white.opacity(0.75))
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.black.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Gắn lại vào Notch"))
                    } else if !isDetachedWindow, let onDetach, !model.isEditingDashboard {
                        Button(action: onDetach) {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme == .zen || theme == .focusTerminal || theme == .retroClock ? .black.opacity(0.5) : .white.opacity(0.55))
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Tách đồng hồ thành cửa sổ nổi"))
                    }
                }
                .padding(7)
            }
        }
        .onHover { hovered = $0 }
    }

    private func togglePlayPause() {
        if running {
            NotchSurfaceController.shared.pausePomodoro()
        } else if paused {
            NotchSurfaceController.shared.resumePomodoro()
        } else {
            NotchSurfaceController.shared.startPomodoro()
        }
    }

    private func reset() {
        NotchSurfaceController.shared.resetPomodoro()
    }

    private func selectPhase(_ phase: NotchPomodoro.Phase) {
        NotchSurfaceController.shared.selectPomodoroPhase(phase)
    }

    // MARK: Theme 1 — Clean (Screenshot 8)

    private var cleanTheme: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.01, 1 - progress)))
                    .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 2) {
                    Text("🍅").font(.system(size: 16))
                    Text(timeString)
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    Text(running ? L10n.t("ĐANG CHẠY") : (paused ? L10n.t("TẠM DỪNG") : L10n.t("SẴN SÀNG")))
                        .font(.system(size: 8.5, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .frame(width: 108, height: 108)

            HStack(spacing: 14) {
                Button(action: togglePlayPause) {
                    Image(systemName: running ? "pause.fill" : "play")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)

                if running || paused {
                    Button(action: reset) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)
            darkPhaseBar
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.075, green: 0.076, blue: 0.088)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.085), lineWidth: 0.75))
    }

    // MARK: Theme 2 — Pixel Dusk

    private var pixelDuskTheme: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color(red: 0.45, green: 0.35, blue: 0.62).opacity(0.35), lineWidth: 5)
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.02, 1 - progress)))
                    .stroke(Color(red: 0.96, green: 0.69, blue: 0.54), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 3) {
                    PixelCatSprite(size: 18)
                    Text(timeString)
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 104, height: 104)

            HStack(spacing: 10) {
                Button(action: togglePlayPause) {
                    Image(systemName: running ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(red: 0.85, green: 0.48, blue: 0.25)))
                }
                .buttonStyle(.plain)

                Button(action: reset) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
            darkPhaseBar
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.165, green: 0.118, blue: 0.243), Color(red: 0.098, green: 0.075, blue: 0.165)], startPoint: .top, endPoint: .bottom))
        )
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color(red: 0.62, green: 0.48, blue: 0.85).opacity(0.28), lineWidth: 0.75))
    }

    // MARK: Theme 3 — Dots (LED Matrix)

    private var dotsTheme: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 4)
            DotMatrixTimeDisplay(text: timeString, dotSize: 3.4, spacing: 1.5, color: .white)
                .frame(height: 44)

            HStack(spacing: 8) {
                Button(action: togglePlayPause) {
                    Text(running ? "PAUSE" : "START")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16)
                        .frame(height: 26)
                        .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)

                if running || paused {
                    Button(action: reset) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)
            darkPhaseBar
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.025, green: 0.025, blue: 0.032)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
    }

    // MARK: Theme 4 — Retro Clock (Cream/Olive Handheld)

    private var retroClockTheme: some View {
        VStack(spacing: 8) {
            VStack(spacing: 3) {
                Text(pomo.phase.titleKey.uppercased())
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.16, green: 0.20, blue: 0.13).opacity(0.7))
                Text(timeString)
                    .font(.system(size: 27, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Color(red: 0.13, green: 0.17, blue: 0.10))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 82)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(red: 0.50, green: 0.54, blue: 0.41)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(red: 0.22, green: 0.24, blue: 0.18), lineWidth: 2))

            HStack(spacing: 8) {
                Button(action: togglePlayPause) {
                    Text(running ? "PAUSE" : "START")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(red: 0.89, green: 0.43, blue: 0.18)))
                }
                .buttonStyle(.plain)

                Button(action: reset) {
                    Text("Reset")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.18, green: 0.18, blue: 0.15))
                        .frame(width: 54, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.12)))
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
            lightPhaseBar(accentUnderline: Color(red: 0.89, green: 0.43, blue: 0.18))
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.84, green: 0.82, blue: 0.72)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.black.opacity(0.15), lineWidth: 1))
    }

    // MARK: Theme 5 — Zen (White Card + Coral Red Sun — Exact Match to Screenshots 9 & 13!)

    private var zenTheme: some View {
        VStack(spacing: 5) {
            Circle()
                .fill(Self.coral)
                .frame(width: 68, height: 68)
                .padding(.top, 2)

            Text(timeString)
                .font(.system(size: 23, weight: .light, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color(red: 0.12, green: 0.12, blue: 0.14))

            Text(L10n.t(pomo.phase.titleKey))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.black.opacity(0.42))

            Button(action: togglePlayPause) {
                Image(systemName: running ? "pause" : "play")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.68))
                    .frame(width: 28, height: 22)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
            lightPhaseBar(accentUnderline: Self.coral)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.96, green: 0.96, blue: 0.97)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75))
    }

    // MARK: Theme 6 — Cyber HUD

    private var cyberHUDTheme: some View {
        let hudRed = Color(red: 0.96, green: 0.28, blue: 0.28)
        return VStack(spacing: 7) {
            HStack {
                Text("SYS // FOCUS")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(hudRed.opacity(0.75))
                Spacer()
                Text("S\(pomo.cycleSlot)")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(hudRed)
            }

            Spacer(minLength: 0)

            Text(timeString)
                .font(.system(size: 30, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(hudRed)
                .shadow(color: hudRed.opacity(0.45), radius: 6)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(hudRed.opacity(0.18))
                    Rectangle().fill(hudRed).frame(width: geo.size.width * CGFloat(max(0.04, 1 - progress)))
                }
            }
            .frame(height: 3)

            HStack(spacing: 8) {
                Button(action: togglePlayPause) {
                    Text(running ? "PAUSE" : "ENGAGE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(hudRed)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(hudRed.opacity(0.7), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button(action: reset) {
                    Text("RST")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(hudRed.opacity(0.75))
                        .frame(width: 40, height: 24)
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(hudRed.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
            darkPhaseBar
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.035, green: 0.025, blue: 0.030)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(hudRed.opacity(0.55), lineWidth: 1))
    }

    // MARK: Theme 7 — Focus Terminal (Retro Handheld — Exact Match to Screenshots 10 & 11!)

    private var focusTerminalTheme: some View {
        VStack(spacing: 7) {
            // Olive green LCD with dark bezel
            VStack(spacing: 3) {
                Text("SESSION \(pomo.cycleSlot)")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.20, green: 0.25, blue: 0.16).opacity(0.75))
                Text(timeString)
                    .font(.system(size: 24, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Color(red: 0.15, green: 0.19, blue: 0.12))
                PixelCatSprite(size: 16)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 82)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(red: 0.624, green: 0.675, blue: 0.541)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color(red: 0.12, green: 0.13, blue: 0.12), lineWidth: 2.2))

            // Coral START/PAUSE & Charcoal RESET pills
            HStack(spacing: 7) {
                Button(action: togglePlayPause) {
                    Text(running ? "PAUSE" : "START")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(Capsule().fill(Self.terminalRed))
                }
                .buttonStyle(.plain)

                Button(action: reset) {
                    Text("RESET")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(Capsule().fill(Color(red: 0.30, green: 0.32, blue: 0.35)))
                }
                .buttonStyle(.plain)
            }

            // Speaker grille dots
            VStack(spacing: 2.5) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 4) {
                        ForEach(0..<18, id: \.self) { _ in
                            Circle().fill(Color.black.opacity(0.20)).frame(width: 2, height: 2)
                        }
                    }
                }
            }
            .padding(.vertical, 1)

            // Recessed Focus | Short | Long buttons
            HStack(spacing: 4) {
                terminalPhaseButton(.focus, label: "Focus")
                terminalPhaseButton(.shortBreak, label: "Short")
                terminalPhaseButton(.longBreak, label: "Long")
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.84, green: 0.85, blue: 0.87)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.black.opacity(0.15), lineWidth: 1))
    }

    private func terminalPhaseButton(_ phase: NotchPomodoro.Phase, label: String) -> some View {
        let active = pomo.phase == phase
        return Button { selectPhase(phase) } label: {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(active ? .white : Color.black.opacity(0.55))
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? Color(red: 0.24, green: 0.26, blue: 0.29) : Color.black.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }

    private var darkPhaseBar: some View {
        HStack(spacing: 3) {
            darkPhaseButton(.focus, titleKey: "Focus")
            darkPhaseButton(.shortBreak, titleKey: "Short")
            darkPhaseButton(.longBreak, titleKey: "Long")
        }
    }

    private func darkPhaseButton(_ phase: NotchPomodoro.Phase, titleKey: String) -> some View {
        let active = pomo.phase == phase
        return Button { selectPhase(phase) } label: {
            Text(titleKey)
                .font(.system(size: 10, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .black : .white.opacity(0.55))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.white : Color.clear))
        }
        .buttonStyle(.plain)
    }

    private func lightPhaseBar(accentUnderline: Color) -> some View {
        HStack(spacing: 4) {
            lightPhaseButton(.focus, label: "Focus", underline: accentUnderline)
            lightPhaseButton(.shortBreak, label: "Short", underline: accentUnderline)
            lightPhaseButton(.longBreak, label: "Long", underline: accentUnderline)
        }
    }

    private func lightPhaseButton(_ phase: NotchPomodoro.Phase, label: String, underline: Color) -> some View {
        let active = pomo.phase == phase
        return Button { selectPhase(phase) } label: {
            VStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 10, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? underline : Color.black.opacity(0.48))
                Rectangle()
                    .fill(active ? underline : Color.clear)
                    .frame(height: 1.5)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Pixel Cat & LED Dot-Matrix Canvas Primitives (Pure SwiftUI, 0 Assets)

struct PixelCatSprite: View {
    var size: CGFloat = 16
    var body: some View {
        Canvas { ctx, canvasSize in
            let grid: [String] = [
                ".X...X.",
                ".XX.XX.",
                "XXXXXXX",
                "X.XXX.X",
                "XXXXXXX",
                ".XXXXX.",
            ]
            let rows = grid.count
            let cols = 7
            let cell = min(canvasSize.width / CGFloat(cols), canvasSize.height / CGFloat(rows))
            let ox = (canvasSize.width - cell * CGFloat(cols)) / 2
            let oy = (canvasSize.height - cell * CGFloat(rows)) / 2
            for (r, line) in grid.enumerated() {
                for (c, ch) in line.enumerated() {
                    let rect = CGRect(x: ox + CGFloat(c) * cell, y: oy + CGFloat(r) * cell, width: cell, height: cell)
                    if ch == "X" {
                        ctx.fill(Path(rect), with: .color(Color(red: 0.88, green: 0.72, blue: 0.62)))
                    } else if r == 3 && (c == 1 || c == 5) {
                        ctx.fill(Path(rect), with: .color(Color(red: 0.12, green: 0.12, blue: 0.14)))
                    }
                }
            }
        }
        .frame(width: size * 1.25, height: size)
    }
}

struct DotMatrixTimeDisplay: View {
    let text: String
    var dotSize: CGFloat = 3.2
    var spacing: CGFloat = 1.4
    var color: Color = .white

    private static let glyphs: [Character: [String]] = [
        "0": ["01110","10001","10011","10101","11001","10001","01110"],
        "1": ["00100","01100","00100","00100","00100","00100","01110"],
        "2": ["01110","10001","00001","00110","01000","10000","11111"],
        "3": ["11110","00001","00001","01110","00001","00001","11110"],
        "4": ["00010","00110","01010","10010","11111","00010","00010"],
        "5": ["11111","10000","11110","00001","00001","10001","01110"],
        "6": ["01110","10000","11110","10001","10001","10001","01110"],
        "7": ["11111","00001","00010","00100","01000","01000","01000"],
        "8": ["01110","10001","10001","01110","10001","10001","01110"],
        "9": ["01110","10001","10001","01111","00001","00001","01110"],
        ":": ["00","00","01","00","01","00","00"],
    ]

    var body: some View {
        HStack(spacing: dotSize * 1.4) {
            ForEach(Array(text.enumerated()), id: \.offset) { _, ch in
                let rows = Self.glyphs[ch] ?? Self.glyphs["0"]!
                VStack(spacing: spacing) {
                    ForEach(0..<rows.count, id: \.self) { r in
                        let rowChars = Array(rows[r])
                        HStack(spacing: spacing) {
                            ForEach(0..<rowChars.count, id: \.self) { c in
                                Circle()
                                    .fill(rowChars[c] == "1" ? color : color.opacity(0.08))
                                    .frame(width: dotSize, height: dotSize)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Visual thumbnail preview used inside Settings -> Timer for all 7 Timer styles (matches Screenshot 12).
struct TimerThemePreviewThumb: View {
    let theme: NotchTimerTheme
    var body: some View {
        Group {
            switch theme {
            case .clean:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.08, green: 0.08, blue: 0.10))
                    Circle().stroke(Color.white, lineWidth: 2.5).frame(width: 44, height: 44)
                    VStack(spacing: 1) {
                        Text("🍅").font(.system(size: 10))
                        Text("25:00").font(.system(size: 8.5, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    }
                }
            case .pixelDusk:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.17, green: 0.12, blue: 0.25))
                    Circle().stroke(Color(red: 0.96, green: 0.69, blue: 0.54), lineWidth: 3.5).frame(width: 42, height: 42)
                    VStack(spacing: 1) {
                        PixelCatSprite(size: 9)
                        Text("25:00").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(.white)
                    }
                }
            case .dots:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.03, green: 0.03, blue: 0.04))
                    DotMatrixTimeDisplay(text: "25:00", dotSize: 1.5, spacing: 0.6, color: .white)
                }
            case .retroClock:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.84, green: 0.82, blue: 0.72))
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(red: 0.48, green: 0.52, blue: 0.39))
                        .frame(width: 48, height: 38)
                        .overlay {
                            Text("25:00").font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundStyle(Color(red: 0.14, green: 0.18, blue: 0.11))
                        }
                }
            case .zen:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.96, green: 0.96, blue: 0.97))
                    Circle().fill(Color(red: 0.965, green: 0.443, blue: 0.443)).frame(width: 44, height: 44)
                    Text("25:00").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(Color(red: 0.14, green: 0.14, blue: 0.16))
                }
            case .cyberHUD:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.04, green: 0.025, blue: 0.03))
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(red: 0.95, green: 0.28, blue: 0.28).opacity(0.6), lineWidth: 1)
                    Text("25:00").font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundStyle(Color(red: 0.96, green: 0.28, blue: 0.28))
                }
            case .focusTerminal:
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.84, green: 0.85, blue: 0.87))
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color(red: 0.62, green: 0.67, blue: 0.54))
                            .frame(width: 48, height: 28)
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.black.opacity(0.75), lineWidth: 1.5))
                            .overlay {
                                Text("25:00").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundStyle(Color(red: 0.15, green: 0.19, blue: 0.12))
                            }
                        HStack(spacing: 4) {
                            Capsule().fill(Color(red: 0.94, green: 0.30, blue: 0.21)).frame(width: 22, height: 10)
                            Capsule().fill(Color(red: 0.30, green: 0.32, blue: 0.35)).frame(width: 22, height: 10)
                        }
                    }
                }
            }
        }
        .frame(width: 64, height: 64)
    }
}

// MARK: - Horizontal Mouse-Wheel Forwarder (Pure AppKit, Swift 6 Safe)

private struct HorizontalWheelScrollForwarder: NSViewRepresentable {
    func makeNSView(context: Context) -> WheelForwarderNSView {
        WheelForwarderNSView()
    }
    func updateNSView(_ nsView: WheelForwarderNSView, context: Context) {}
    static func dismantleNSView(_ nsView: WheelForwarderNSView, coordinator: ()) {
        nsView.teardownMonitor()
    }
}

private final class WheelForwarderNSView: NSView {
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                let loc = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(loc) else { return event }
                if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), abs(event.scrollingDeltaY) > 0.5,
                   let scrollView = self.enclosingScrollView {
                    let clip = scrollView.contentView
                    var origin = clip.bounds.origin
                    let maxX = max(0, (scrollView.documentView?.frame.width ?? 0) - clip.bounds.width)
                    let step = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY : -event.scrollingDeltaY * 14
                    origin.x = min(maxX, max(0, origin.x + step))
                    clip.scroll(to: origin)
                    scrollView.reflectScrolledClipView(clip)
                    return nil
                }
                return event
            }
        } else if window == nil {
            teardownMonitor()
        }
    }

    @MainActor
    func teardownMonitor() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }
}
