import Foundation

/// Pure Dynamic Island Home ("Tổng quan") snapshot rules.
///
/// Aggregates read-only snapshots from already-enabled modules (Now Playing, Calendar, and active work:
/// Clock suite, AI Agents, Drop Tray files) without starting monitors, requesting permissions, or performing
/// network / EventKit calls. Kept pure Foundation so `Tests/XFinderLogicTests` verifies gating, priority,
/// empty state, layout columns, and destination routing without AppKit.
enum NotchHomeRules {
    struct NowPlayingInput: Equatable, Sendable {
        var headline: String
        var subline: String
        var isPlaying: Bool
        var appName: String?

        var hasContent: Bool {
            !headline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    struct CalendarInput: Equatable, Sendable {
        var isAuthorized: Bool
        var title: String?
        var start: Date?
        var end: Date?
        var isAllDay: Bool
        var hasMeetingLink: Bool
        var todayCount: Int

        var hasContent: Bool {
            guard isAuthorized, let title else { return false }
            return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    struct ActiveWorkInput: Equatable, Sendable {
        var clockLabel: String?
        var clockMode: NotchClockMode = .countdown
        var clockSymbol: String = "timer"
        var clockPaused: Bool = false

        var agentCount: Int = 0
        var agentsNeedingYou: Int = 0
        var agentBusy: Bool = false

        var stagedFileCount: Int = 0
        var hasActiveFileTask: Bool = false
    }

    struct Input: Equatable, Sendable {
        var catalog: NotchTabCatalogState
        var availability: NotchDestinationAvailability
        var now: Date
        var nowPlaying: NowPlayingInput?
        var calendar: CalendarInput?
        var activeWork: ActiveWorkInput
        /// Optional self-destination ID (e.g. `.home`) excluded from quick-open links.
        var excludedQuickDestinationID: NotchDestinationID? = nil
    }

    enum CardKind: String, Equatable, Hashable, Sendable {
        case nowPlaying
        case calendar
        case activeWork
    }

    enum CardTint: String, Equatable, Hashable, Sendable {
        case pink
        case red
        case orange
        case purple
        case mint
        case cyan
    }

    enum CardBadge: Equatable, Sendable {
        case status(key: String)
        case countWaiting(Int)
        case none
    }

    enum CardSubtitle: Equatable, Sendable {
        case literal(String)
        case statusKey(String)
        case clockTime(label: String, paused: Bool)
        case agentCount(total: Int, waiting: Int, busy: Bool)
        case fileCount(Int, activeTask: Bool)
        case calendarTime(start: Date, inProgress: Bool)
    }

    struct Card: Equatable, Identifiable, Sendable {
        var id: String { kind.rawValue }
        var kind: CardKind
        var destination: NotchGalleryDestination
        var destinationID: NotchDestinationID
        var headerKey: String
        var symbol: String
        var tint: CardTint
        var titleLiteral: String?
        var titleKey: String?
        var subtitle: CardSubtitle
        var badge: CardBadge
        /// Number of additional active work subsystems beyond the lead active-work item.
        var extraActiveCount: Int = 0
    }

    struct Snapshot: Equatable, Sendable {
        var cards: [Card]
        var quickDestinations: [NotchDestinationID]

        var isEmpty: Bool { cards.isEmpty }

        /// Wide canvas (612 pt) lays 1–3 cards side by side; narrow canvas (382 pt) stacks in 1 column.
        func layoutColumns(isNarrow: Bool) -> Int {
            guard !cards.isEmpty else { return 1 }
            return isNarrow ? 1 : min(3, cards.count)
        }
    }

    static func build(_ input: Input) -> Snapshot {
        var cards: [Card] = []

        if let npCard = buildNowPlayingCard(input) {
            cards.append(npCard)
        }
        if let calCard = buildCalendarCard(input) {
            cards.append(calCard)
        }
        if let workCard = buildActiveWorkCard(input) {
            cards.append(workCard)
        }

        let quick = input.catalog
            .visibleDestinations(availability: input.availability)
            .filter { $0 != input.excludedQuickDestinationID }
            .prefix(4)

        return Snapshot(cards: cards, quickDestinations: Array(quick))
    }

    /// Formats a calendar event start time as `"HH:mm"` in the supplied time zone (pure, deterministic in tests).
    static func formatEventTime(_ date: Date, timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute], from: date)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        return String(format: "%02d:%02d", h, m)
    }

    // MARK: - Card Builders

    private static func buildNowPlayingCard(_ input: Input) -> Card? {
        guard input.catalog.isOpenable(.nowPlaying, availability: input.availability),
              let np = input.nowPlaying,
              np.hasContent else { return nil }

        let trimmedSubline = np.subline.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedApp = (np.appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle: CardSubtitle
        if !trimmedSubline.isEmpty {
            subtitle = .literal(trimmedSubline)
        } else if !trimmedApp.isEmpty {
            subtitle = .literal(trimmedApp)
        } else {
            subtitle = .statusKey(np.isPlaying ? "Đang phát" : "Đang tạm dừng")
        }

        return Card(
            kind: .nowPlaying,
            destination: .page(.nowPlaying),
            destinationID: .nowPlaying,
            headerKey: "Đang phát",
            symbol: np.isPlaying ? "waveform" : "music.note",
            tint: .pink,
            titleLiteral: np.headline.trimmingCharacters(in: .whitespacesAndNewlines),
            titleKey: nil,
            subtitle: subtitle,
            badge: .status(key: np.isPlaying ? "Đang phát" : "Đang tạm dừng")
        )
    }

    private static func buildCalendarCard(_ input: Input) -> Card? {
        guard input.catalog.isOpenable(.calendar, availability: input.availability),
              let cal = input.calendar,
              cal.hasContent,
              let title = cal.title?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }

        let inProgress: Bool = {
            guard !cal.isAllDay, let start = cal.start else { return false }
            let end = cal.end ?? start
            return start <= input.now && end > input.now
        }()

        let subtitle: CardSubtitle
        if let start = cal.start, !cal.isAllDay {
            subtitle = .calendarTime(start: start, inProgress: inProgress)
        } else {
            subtitle = .statusKey("Lịch sắp tới")
        }

        let badge: CardBadge
        if cal.hasMeetingLink {
            badge = .status(key: "Cuộc họp")
        } else if inProgress {
            badge = .status(key: "Đang diễn ra")
        } else {
            badge = .none
        }

        return Card(
            kind: .calendar,
            destination: .page(.calendar),
            destinationID: .calendar,
            headerKey: "Lịch sắp tới",
            symbol: "calendar",
            tint: .red,
            titleLiteral: title,
            titleKey: nil,
            subtitle: subtitle,
            badge: badge
        )
    }

    private static func buildActiveWorkCard(_ input: Input) -> Card? {
        let work = input.activeWork
        let agentsOpenable = input.catalog.isOpenable(.agents, availability: input.availability)
        let timerOpenable = input.catalog.isOpenable(.timer, availability: input.availability)
        let filesOpenable = input.catalog.isOpenable(.files, availability: input.availability)

        let hasAgents = agentsOpenable && work.agentCount > 0
        let hasTimer = timerOpenable && !(work.clockLabel ?? "").isEmpty
        let hasFiles = filesOpenable && (work.stagedFileCount > 0 || work.hasActiveFileTask)

        let activeSubsystems = [hasAgents, hasTimer, hasFiles].filter { $0 }.count
        guard activeSubsystems > 0 else { return nil }
        let extras = max(0, activeSubsystems - 1)

        // Priority mirrors `NotchCollapsedSignal`: agents waiting > running clock > files > paused clock > agents live.
        if hasAgents && work.agentsNeedingYou > 0 {
            return Card(
                kind: .activeWork,
                destination: .page(.agents),
                destinationID: .agents,
                headerKey: "Tác vụ đang chạy",
                symbol: "terminal.fill",
                tint: .purple,
                titleLiteral: nil,
                titleKey: "Agent AI",
                subtitle: .agentCount(total: work.agentCount, waiting: work.agentsNeedingYou, busy: work.agentBusy),
                badge: .countWaiting(work.agentsNeedingYou),
                extraActiveCount: extras
            )
        }

        if hasTimer, let label = work.clockLabel, !work.clockPaused {
            return Card(
                kind: .activeWork,
                destination: .page(.timer),
                destinationID: .timer,
                headerKey: "Tác vụ đang chạy",
                symbol: work.clockSymbol,
                tint: .orange,
                titleLiteral: label,
                titleKey: nil,
                subtitle: .clockTime(label: work.clockMode.titleKey, paused: false),
                badge: .status(key: "Đang chạy"),
                extraActiveCount: extras
            )
        }

        if hasFiles {
            return Card(
                kind: .activeWork,
                destination: .page(.files),
                destinationID: .files,
                headerKey: "Tác vụ đang chạy",
                symbol: "tray.fill",
                tint: .mint,
                titleLiteral: nil,
                titleKey: work.hasActiveFileTask ? "Đang xử lý tệp" : "Khay",
                subtitle: .fileCount(work.stagedFileCount, activeTask: work.hasActiveFileTask),
                badge: work.hasActiveFileTask ? .status(key: "Đang chạy") : .none,
                extraActiveCount: extras
            )
        }

        if hasTimer, let label = work.clockLabel {
            return Card(
                kind: .activeWork,
                destination: .page(.timer),
                destinationID: .timer,
                headerKey: "Tác vụ đang chạy",
                symbol: work.clockSymbol,
                tint: .orange,
                titleLiteral: label,
                titleKey: nil,
                subtitle: .clockTime(label: work.clockMode.titleKey, paused: true),
                badge: .status(key: "Đang tạm dừng"),
                extraActiveCount: extras
            )
        }

        if hasAgents {
            return Card(
                kind: .activeWork,
                destination: .page(.agents),
                destinationID: .agents,
                headerKey: "Tác vụ đang chạy",
                symbol: "terminal.fill",
                tint: .purple,
                titleLiteral: nil,
                titleKey: "Agent AI",
                subtitle: .agentCount(total: work.agentCount, waiting: 0, busy: work.agentBusy),
                badge: work.agentBusy ? .status(key: "Đang bận") : .none,
                extraActiveCount: extras
            )
        }

        return nil
    }
}

// MARK: - Dynamic Notch Dashboard Card Rail & Edit Mode Rules (Pure Foundation)

/// Every card available on the Dynamic Notch Home Horizontal Card Rail:
/// the 10 core cards from the Dynamic Notch specification PLUS every existing XFinder module
/// converted into an independently toggleable, reorderable Dashboard Card so zero features are lost.
enum NotchDashboardCardID: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    // Core Dynamic Notch Dashboard Cards (enabled by default)
    case music
    case timer
    case github
    case aiApps
    case favoriteApps
    case projects
    case todos
    case personalNote
    case quotes
    case calendar
    case files
    // Existing XFinder Modules Converted to Toggleable Dashboard Cards
    case clipboard
    case aiUsage
    case system
    case audio
    case weather
    case stocks
    case revenue
    case websiteAnalytics
    case appUsage
    case reminders
    case notes
    case links
    case emoji
    case units
    case capture
    case mirror
    case teleprompter
    case sounds
    case imageConvert
    case shortcuts
    case localChat
    case message
    case feedback
    case profilePhoto

    var id: String { rawValue }

    var isCoreDefault: Bool {
        Self.defaultEnabled.contains(self)
    }

    static let defaultEnabled: Set<NotchDashboardCardID> = [
        .music, .timer, .github, .aiApps, .favoriteApps, .projects,
        .todos, .personalNote, .quotes, .profilePhoto,
    ]

    var titleKey: String {
        switch self {
        case .music: return "Đang phát"
        case .timer: return "Đồng hồ tập trung"
        case .github: return "Hoạt động GitHub"
        case .aiApps: return "Ứng dụng AI"
        case .favoriteApps: return "Ứng dụng yêu thích"
        case .projects: return "Thư mục dự án"
        case .todos: return "Việc cần làm"
        case .personalNote: return "Ghi chú nhanh"
        case .quotes: return "Trích dẫn"
        case .calendar: return "Lịch & Cuộc họp"
        case .files: return "Khay thả tệp"
        case .clipboard: return "Clipboard"
        case .aiUsage: return "Hạn mức AI"
        case .system: return "Hệ thống"
        case .audio: return "Âm lượng & Loa"
        case .weather: return "Thời tiết"
        case .stocks: return "Chứng khoán"
        case .revenue: return "Doanh thu"
        case .websiteAnalytics: return "Phân tích web"
        case .appUsage: return "Thời gian dùng ứng dụng"
        case .reminders: return "Lời nhắc"
        case .notes: return "Ghi chú"
        case .links: return "Liên kết nhanh"
        case .emoji: return "Emoji"
        case .units: return "Đổi đơn vị"
        case .capture: return "Chụp màn hình"
        case .mirror: return "Gương"
        case .teleprompter: return "Máy nhắc chữ"
        case .sounds: return "Âm thanh nền"
        case .imageConvert: return "Đổi định dạng ảnh"
        case .shortcuts: return "Phím tắt Apple"
        case .localChat: return "Trò chuyện AI cục bộ"
        case .message: return "Tin nhắn nhanh"
        case .feedback: return "Góp ý & Chẩn đoán"
        case .profilePhoto: return "Ảnh đại diện"
        }
    }

    var symbol: String {
        switch self {
        case .music: return "music.note"
        case .timer: return "timer"
        case .github: return "chevron.left.forwardslash.chevron.right"
        case .aiApps: return "sparkles"
        case .favoriteApps: return "square.grid.2x2.fill"
        case .projects: return "folder.fill"
        case .todos: return "checklist"
        case .personalNote: return "square.and.pencil"
        case .quotes: return "quote.opening"
        case .calendar: return "calendar"
        case .files: return "tray.and.arrow.down.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .aiUsage: return "gauge.with.dots.needle.67percent"
        case .system: return "cpu"
        case .audio: return "speaker.wave.2.fill"
        case .weather: return "cloud.sun.fill"
        case .stocks: return "chart.line.uptrend.xyaxis"
        case .revenue: return "dollarsign.circle.fill"
        case .websiteAnalytics: return "chart.bar.xaxis"
        case .appUsage: return "hourglass"
        case .reminders: return "bell.badge.fill"
        case .notes: return "note.text"
        case .links: return "link"
        case .emoji: return "face.smiling"
        case .units: return "arrow.left.arrow.right"
        case .capture: return "camera.viewfinder"
        case .mirror: return "person.crop.rectangle"
        case .teleprompter: return "text.alignleft"
        case .sounds: return "waveform.circle.fill"
        case .imageConvert: return "photo.on.rectangle.angled"
        case .shortcuts: return "bolt.fill"
        case .localChat: return "bubble.left.and.bubble.right.fill"
        case .message: return "paperplane.fill"
        case .feedback: return "exclamationmark.bubble.fill"
        case .profilePhoto: return "person.crop.circle.fill"
        }
    }

    /// Maps the card to its full-view Notch destination when clicked (nil for pure inline cards).
    var notchDestination: NotchDestinationID? {
        switch self {
        case .music: return .nowPlaying
        case .timer: return .timer
        case .aiApps: return .agents
        case .favoriteApps, .projects, .quotes, .profilePhoto, .github: return nil
        case .todos: return .todos
        case .personalNote: return .scratchpad
        case .calendar: return .calendar
        case .files: return .files
        case .clipboard: return .clipboard
        case .aiUsage: return .aiUsage
        case .system: return .system
        case .audio: return .audio
        case .weather: return .weather
        case .stocks: return .stocks
        case .revenue: return .revenue
        case .websiteAnalytics: return .websiteAnalytics
        case .appUsage: return .appUsage
        case .reminders: return .reminders
        case .notes: return .notes
        case .links: return .links
        case .emoji: return .emoji
        case .units: return .units
        case .capture: return .capture
        case .mirror: return .mirror
        case .teleprompter: return .teleprompter
        case .sounds: return .sounds
        case .imageConvert: return .imageConvert
        case .shortcuts: return .shortcuts
        case .localChat: return .localChat
        case .message: return .message
        case .feedback: return .feedback
        }
    }
}

enum NotchDashboardPreset: String, CaseIterable, Identifiable, Sendable {
    case programmer
    case personal

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .programmer: return "Lập trình viên"
        case .personal: return "Cá nhân"
        }
    }

    var subtitleKey: String {
        switch self {
        case .programmer: return "AI, đồng hồ tập trung, dự án, việc cần làm & hệ thống"
        case .personal: return "Nhạc, lịch, ghi chú, thời tiết & tiện ích hằng ngày"
        }
    }

    var enabledCards: [NotchDashboardCardID] {
        switch self {
        case .programmer:
            return [.music, .timer, .github, .aiApps, .favoriteApps, .projects, .todos, .personalNote, .quotes, .profilePhoto]
        case .personal:
            return [.music, .timer, .calendar, .personalNote, .todos, .quotes, .favoriteApps, .weather, .files, .profilePhoto]
        }
    }
}

struct NotchDashboardLayoutState: Codable, Equatable, Sendable {
    static let storageKey = "notch.dashboardLayout.v1"

    var order: [NotchDashboardCardID]
    var enabled: Set<NotchDashboardCardID>

    static var defaultState: NotchDashboardLayoutState {
        NotchDashboardLayoutState(
            order: NotchDashboardCardID.allCases,
            enabled: NotchDashboardCardID.defaultEnabled
        )
    }

    var visibleCards: [NotchDashboardCardID] {
        order.filter { enabled.contains($0) }
    }

    func normalized() -> NotchDashboardLayoutState {
        var seen = Set<NotchDashboardCardID>()
        var cleanOrder: [NotchDashboardCardID] = []
        for id in order where seen.insert(id).inserted {
            cleanOrder.append(id)
        }
        for id in NotchDashboardCardID.allCases where seen.insert(id).inserted {
            cleanOrder.append(id)
        }
        return NotchDashboardLayoutState(order: cleanOrder, enabled: enabled)
    }

    func toggling(_ id: NotchDashboardCardID) -> NotchDashboardLayoutState {
        var next = normalized()
        if next.enabled.contains(id) {
            next.enabled.remove(id)
        } else {
            next.enabled.insert(id)
        }
        return next
    }

    /// Moves `source` to the slot currently occupied by `target` within the global `order`.
    func moving(_ source: NotchDashboardCardID, to target: NotchDashboardCardID) -> NotchDashboardLayoutState {
        guard source != target else { return self }
        var next = normalized()
        guard let fromIdx = next.order.firstIndex(of: source),
              let toIdx = next.order.firstIndex(of: target) else { return next }
        let item = next.order.remove(at: fromIdx)
        next.order.insert(item, at: toIdx)
        return next
    }

    /// Moves `id` left (`-1`) or right (`+1`) among currently visible cards.
    func movingVisible(_ id: NotchDashboardCardID, by delta: Int) -> NotchDashboardLayoutState {
        let vis = visibleCards
        guard let visIdx = vis.firstIndex(of: id) else { return self }
        let destVisIdx = visIdx + delta
        guard destVisIdx >= 0, destVisIdx < vis.count else { return self }
        return moving(id, to: vis[destVisIdx])
    }

    func applyingPreset(_ preset: NotchDashboardPreset) -> NotchDashboardLayoutState {
        let preferred = preset.enabledCards
        let rest = NotchDashboardCardID.allCases.filter { !preferred.contains($0) }
        return NotchDashboardLayoutState(order: preferred + rest, enabled: Set(preferred))
    }

    static func encode(_ state: NotchDashboardLayoutState) -> Data {
        (try? JSONEncoder().encode(state.normalized())) ?? Data()
    }

    static func decode(_ data: Data?) -> NotchDashboardLayoutState {
        guard let data, !data.isEmpty,
              let decoded = try? JSONDecoder().decode(NotchDashboardLayoutState.self, from: data) else {
            return .defaultState
        }
        return decoded.normalized()
    }
}

struct NotchDashboardProject: Codable, Equatable, Identifiable, Sendable {
    static let storageKey = "notch.dashboardProjects.v1"

    var id: UUID = UUID()
    var name: String
    var path: String

    static func encode(_ list: [NotchDashboardProject]) -> Data {
        (try? JSONEncoder().encode(list)) ?? Data()
    }

    static func decode(_ data: Data?) -> [NotchDashboardProject] {
        guard let data, !data.isEmpty,
              let decoded = try? JSONDecoder().decode([NotchDashboardProject].self, from: data) else {
            return []
        }
        return decoded.filter { !$0.path.isEmpty }
    }
}

struct NotchDashboardFavoriteApp: Codable, Equatable, Identifiable, Sendable {
    static let storageKey = "notch.dashboardFavoriteApps.v1"

    var id: String { path }
    var name: String
    var path: String

    static func encode(_ list: [NotchDashboardFavoriteApp]) -> Data {
        (try? JSONEncoder().encode(list)) ?? Data()
    }

    static func decode(_ data: Data?) -> [NotchDashboardFavoriteApp] {
        guard let data, !data.isEmpty,
              let decoded = try? JSONDecoder().decode([NotchDashboardFavoriteApp].self, from: data) else {
            return []
        }
        return decoded.filter { !$0.path.isEmpty }
    }
}

enum NotchDashboardQuotes {
    struct Quote: Equatable, Sendable {
        let text: String
        let author: String
    }

    static let catalog: [Quote] = [
        Quote(text: "Simplicity is the ultimate sophistication.", author: "Steve Jobs"),
        Quote(text: "Premature optimization is the root of all evil.", author: "Donald Knuth"),
        Quote(text: "Clean code always looks like it was written by someone who cares.", author: "Robert C. Martin"),
        Quote(text: "Focus is a matter of deciding what things you are not going to do.", author: "John Carmack"),
        Quote(text: "Good design is as little design as possible.", author: "Dieter Rams"),
        Quote(text: "Simplicity is prerequisite for reliability.", author: "Edsger W. Dijkstra"),
        Quote(text: "Make it work, make it right, make it fast.", author: "Kent Beck"),
        Quote(text: "Talk is cheap. Show me the code.", author: "Linus Torvalds"),
        Quote(text: "Simple things should be simple, complex things should be possible.", author: "Alan Kay"),
        Quote(text: "The most dangerous phrase is: we've always done it this way.", author: "Grace Hopper"),
    ]

    static func quote(at index: Int) -> Quote {
        guard !catalog.isEmpty else { return Quote(text: "", author: "") }
        let normalized = ((index % catalog.count) + catalog.count) % catalog.count
        return catalog[normalized]
    }

    static func nextIndex(after index: Int) -> Int {
        guard !catalog.isEmpty else { return 0 }
        return (((index % catalog.count) + catalog.count) + 1) % catalog.count
    }
}

// MARK: - Music Card Alignment & Paused Media Rules (BuildNotch Spec §3.1.B & §4.6)

enum NotchMusicCardAlignment: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case top
    case middle
    case bottom

    static let storageKey = "notch.music.cardAlignment.v1"
    static let showPausedInPillKey = "notch.music.showPausedInPill.v1"

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .top: return "Trên"
        case .middle: return "Giữa"
        case .bottom: return "Dưới"
        }
    }

    static func parse(_ raw: String?) -> NotchMusicCardAlignment {
        guard let raw, let parsed = NotchMusicCardAlignment(rawValue: raw) else { return .bottom }
        return parsed
    }
}

// MARK: - Pure Developer Tools Formatter (JSON Pretty/Minify & UTF-8 Base64)

enum NotchDevToolsRules {
    enum FormatError: Error, Equatable, Sendable {
        case emptyInput
        case invalidJSON
        case invalidBase64
        case invalidUTF8
    }

    static func formatJSON(_ raw: String) -> Result<String, FormatError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyInput) }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let out = String(data: pretty, encoding: .utf8) else {
            return .failure(.invalidJSON)
        }
        return .success(out)
    }

    static func minifyJSON(_ raw: String) -> Result<String, FormatError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyInput) }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let compact = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let out = String(data: compact, encoding: .utf8) else {
            return .failure(.invalidJSON)
        }
        return .success(out)
    }

    static func encodeBase64(_ raw: String) -> String {
        Data(raw.utf8).base64EncodedString()
    }

    static func decodeBase64(_ raw: String) -> Result<String, FormatError> {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return .failure(.emptyInput) }
        guard let data = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters]) else {
            return .failure(.invalidBase64)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(.invalidUTF8)
        }
        return .success(text)
    }
}

// MARK: - Pure GitHub Activity Heatmap Rules (7×18 Grid, Public Calendar & GraphQL)

enum NotchGitHubRules {
    static let usernameStorageKey = "notch.github.username.v1"
    static let weeksCount = 18
    static let daysPerWeek = 7

    struct DayCell: Equatable, Hashable, Sendable {
        let date: String
        let count: Int
        let level: Int // 0...4
    }

    struct Snapshot: Equatable, Sendable {
        let username: String
        let avatarURL: String?
        let totalContributions: Int
        /// Exactly up to 18 columns (oldest -> newest), each column up to 7 rows (Sun -> Sat).
        let weeks: [[DayCell]]
        let fetchedAt: Date
    }

    /// Parses GitHub's public `/users/<username>/contributions` HTML fragment into a 7×18 heatmap grid.
    static func parseContributionsHTML(_ html: String, username: String, now: Date = Date()) -> Snapshot? {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else { return nil }
        // Match <td ... data-date="YYYY-MM-DD" ... data-level="0..4" ...> in any attribute order.
        guard let tdRegex = try? NSRegularExpression(pattern: #"<td\b[^>]*data-date="(\d{4}-\d{2}-\d{2})"[^>]*>"#, options: [.caseInsensitive]),
              let levelRegex = try? NSRegularExpression(pattern: #"data-level="([0-4])""#, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = html as NSString
        let matches = tdRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var byDate: [String: DayCell] = [:]
        for m in matches {
            let tag = ns.substring(with: m.range)
            let date = ns.substring(with: m.range(at: 1))
            var level = 0
            if let lm = levelRegex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) {
                level = Int((tag as NSString).substring(with: lm.range(at: 1))) ?? 0
            }
            byDate[date] = DayCell(date: date, count: level, level: min(4, max(0, level)))
        }
        guard !byDate.isEmpty else { return nil }

        let sortedDays = byDate.keys.sorted().compactMap { byDate[$0] }
        let trailing = Array(sortedDays.suffix(weeksCount * daysPerWeek))
        let weeks = chunkWeeks(trailing)

        // Extract total contributions banner count if present ("1,234 contributions in the last year").
        var total = trailing.reduce(0) { $0 + $1.level }
        if let countRegex = try? NSRegularExpression(pattern: #"([\d,]+)\s+contributions?"#, options: [.caseInsensitive]),
           let cm = countRegex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) {
            let digits = ns.substring(with: cm.range(at: 1)).replacingOccurrences(of: ",", with: "")
            if let parsed = Int(digits) { total = parsed }
        }

        return Snapshot(
            username: cleanUser,
            avatarURL: "https://github.com/\(cleanUser).png?size=96",
            totalContributions: total,
            weeks: weeks,
            fetchedAt: now
        )
    }

    /// Parses GitHub GraphQL `user.contributionsCollection.contributionCalendar` JSON (supports private contributions with PAT).
    static func parseGraphQLContributions(_ data: Data, username: String, now: Date = Date()) -> Snapshot? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let user = dataObj["user"] as? [String: Any],
              let collection = user["contributionsCollection"] as? [String: Any],
              let cal = collection["contributionCalendar"] as? [String: Any],
              let rawWeeks = cal["weeks"] as? [[String: Any]] else { return nil }

        let tailWeeks = rawWeeks.suffix(weeksCount)
        var parsedWeeks: [[DayCell]] = []
        var windowSum = 0
        for wk in tailWeeks {
            let days = (wk["contributionDays"] as? [[String: Any]]) ?? []
            var col: [DayCell] = []
            for d in days.prefix(daysPerWeek) {
                let date = (d["date"] as? String) ?? ""
                let count = (d["contributionCount"] as? NSNumber)?.intValue ?? 0
                let lvlName = ((d["contributionLevel"] as? String) ?? "").uppercased()
                let level: Int = {
                    switch lvlName {
                    case "FIRST_QUARTILE": return 1
                    case "SECOND_QUARTILE": return 2
                    case "THIRD_QUARTILE": return 3
                    case "FOURTH_QUARTILE": return 4
                    default:
                        if count <= 0 { return 0 }
                        if count <= 2 { return 1 }
                        if count <= 5 { return 2 }
                        if count <= 9 { return 3 }
                        return 4
                    }
                }()
                windowSum += count
                col.append(DayCell(date: date, count: count, level: level))
            }
            if !col.isEmpty { parsedWeeks.append(col) }
        }
        guard !parsedWeeks.isEmpty else { return nil }
        let avatar = (user["avatarUrl"] as? String) ?? "https://github.com/\(username).png?size=96"
        return Snapshot(
            username: username,
            avatarURL: avatar,
            totalContributions: windowSum,
            weeks: parsedWeeks,
            fetchedAt: now
        )
    }

    private static func chunkWeeks(_ days: [DayCell]) -> [[DayCell]] {
        var cols: [[DayCell]] = []
        var idx = 0
        while idx < days.count {
            let end = min(days.count, idx + daysPerWeek)
            cols.append(Array(days[idx..<end]))
            idx = end
        }
        return Array(cols.suffix(weeksCount))
    }
}
