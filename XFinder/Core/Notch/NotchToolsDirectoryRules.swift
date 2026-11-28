import Foundation

/// XF-ISLAND-OPTION-A — UX grouping for all 31 canonical Dynamic Island destinations.
/// Every group title key is verified present in `XFinder/Resources/L10n.strings.json`.
enum NotchToolsDirectoryGroup: String, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    case overview
    case filesAndImages
    case media
    case aiAndWork
    case time
    case utilities
    case data

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .overview: return "Tổng quan"
        case .filesAndImages: return "Tệp"
        case .media: return "Âm thanh"
        case .aiAndWork: return "Agent AI"
        case .time: return "Thời gian"
        case .utilities: return "Tiện ích"
        case .data: return "Thông tin"
        }
    }

    /// Exact partition of `NotchDestinationCatalog.canonicalOrder` (31 IDs; `fileBrowser` excluded).
    var destinationIDs: [NotchDestinationID] {
        switch self {
        case .overview:
            return [.home]
        case .filesAndImages:
            return [.files, .clipboard, .capture, .imageConvert, .links]
        case .media:
            return [.nowPlaying, .audio, .sounds, .mirror, .teleprompter]
        case .aiAndWork:
            return [.agents, .aiUsage, .localChat, .message, .feedback]
        case .time:
            return [.calendar, .reminders, .timer, .todos]
        case .utilities:
            return [.system, .units, .appUsage, .shortcuts, .notes, .scratchpad, .emoji]
        case .data:
            return [.weather, .stocks, .revenue, .websiteAnalytics]
        }
    }
}

/// Pure Foundation rules for Option A:
/// - 7-group partition of all 31 baseline Dynamic Island destinations (zero drops, zero duplicates),
/// - separate pin storage (`notch.pinnedTools.v1`) with explicit empty sentinel `"v1:none"`,
/// - width-capped single-row toolbar plan (narrow = 3, wide = 5; no horizontal scrolling),
/// - catalog-only VI/EN diacritic-insensitive (`đ` -> `d`) search,
/// - separation of enabled-but-unready destinations with Settings targets.
enum NotchToolsDirectoryRules {
    static let pinnedStorageKey = "notch.pinnedTools.v1"
    static let maxPinnedSlotsStorageKey = "notch.maxPinnedSlots.v1"
    static let pinnedFormatPrefix = "v1:"
    static let pinnedEmptySentinel = "v1:none"
    static let defaultPinSuggestionLimit = 5
    static let narrowMaxPinnedSlots = 3
    static let minConfigurablePinnedSlots = 4
    static let maxConfigurablePinnedSlots = 20
    static let wideMaxPinnedSlots = 12

    static func clampedWidePinnedSlots(_ raw: Int?) -> Int {
        guard let raw else { return wideMaxPinnedSlots }
        return min(max(raw, minConfigurablePinnedSlots), maxConfigurablePinnedSlots)
    }

    static let preferredDefaultPins: [NotchDestinationID] = [
        .files, .timer, .system, .aiUsage, .clipboard
    ]

    static let allGroupedIDs: [NotchDestinationID] = NotchToolsDirectoryGroup.allCases.flatMap(\.destinationIDs)

    static func group(for id: NotchDestinationID) -> NotchToolsDirectoryGroup? {
        NotchToolsDirectoryGroup.allCases.first { $0.destinationIDs.contains(id) }
    }

    // MARK: - Pin Storage (`notch.pinnedTools.v1`)

    /// Parses persisted pin configuration.
    /// - `nil` or `""` -> `nil` (unset; caller should apply default suggestions).
    /// - `"v1:none"` or `"v1:"` -> `[]` (intentional empty pin list; never overwritten by defaults).
    /// - `"v1:id1,id2,..."` -> deduplicated IDs with `.home` and `.fileBrowser` stripped and unknown tokens dropped.
    static func parsePinned(_ raw: String?) -> [NotchDestinationID]? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed == pinnedEmptySentinel {
            return []
        }
        let hasPrefix = trimmed.hasPrefix(pinnedFormatPrefix)
        let body = hasPrefix ? String(trimmed.dropFirst(pinnedFormatPrefix.count)) : trimmed
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasPrefix && cleanBody.isEmpty {
            return []
        }
        var parsed: [NotchDestinationID] = []
        var seen = Set<NotchDestinationID>()
        for token in cleanBody.split(separator: ",") {
            let piece = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = NotchDestinationID(rawValue: piece),
                  isPinnable(id),
                  seen.insert(id).inserted else { continue }
            parsed.append(id)
        }
        return parsed
    }

    /// Canonical serialization (`"v1:none"` when empty, else `"v1:id1,id2,..."`).
    static func serializePinned(_ pinned: [NotchDestinationID]) -> String {
        let normalized = normalizePinned(pinned)
        guard !normalized.isEmpty else { return pinnedEmptySentinel }
        return "\(pinnedFormatPrefix)\(normalized.map(\.rawValue).joined(separator: ","))"
    }

    /// Default pin suggestions derived from openable catalog destinations, excluding `.home` (dedicated Overview slot).
    static func defaultPinned(
        catalog: NotchTabCatalogState,
        availability: NotchDestinationAvailability,
        limit: Int = defaultPinSuggestionLimit
    ) -> [NotchDestinationID] {
        guard limit > 0 else { return [] }
        let openable = catalog.visibleDestinations(availability: availability).filter(isPinnable)
        let openableSet = Set(openable)
        var result: [NotchDestinationID] = []
        var seen = Set<NotchDestinationID>()

        for preferred in preferredDefaultPins where openableSet.contains(preferred) && seen.insert(preferred).inserted {
            result.append(preferred)
            if result.count >= limit { return result }
        }
        for id in openable where seen.insert(id).inserted {
            result.append(id)
            if result.count >= limit { return result }
        }
        return result
    }

    /// Resolves persisted pins against defaults while honoring intentional empty (`"v1:none"`).
    static func resolvedPinned(
        raw: String?,
        catalog: NotchTabCatalogState,
        availability: NotchDestinationAvailability
    ) -> [NotchDestinationID] {
        if let explicit = parsePinned(raw) {
            return explicit
        }
        return defaultPinned(catalog: catalog, availability: availability)
    }

    /// Toggles pin state for a pinnable destination without mutating `notch.tabCatalog.v1`.
    static func togglingPin(
        _ id: NotchDestinationID,
        in current: [NotchDestinationID]
    ) -> [NotchDestinationID] {
        let normalized = normalizePinned(current)
        guard isPinnable(id) else { return normalized }
        if let idx = normalized.firstIndex(of: id) {
            var copy = normalized
            copy.remove(at: idx)
            return copy
        }
        return normalized + [id]
    }

    /// Reorders a pinned destination up (`delta = -1`) or down (`delta = +1`) within the pinned bar order
    /// without mutating `notch.tabCatalog.v1`.
    static func movingPin(
        _ id: NotchDestinationID,
        by delta: Int,
        in current: [NotchDestinationID]
    ) -> [NotchDestinationID] {
        var copy = normalizePinned(current)
        guard let i = copy.firstIndex(of: id) else { return copy }
        let j = i + delta
        guard j >= 0, j < copy.count else { return copy }
        copy.swapAt(i, j)
        return copy
    }

    /// Moves a pinned destination directly to the index of `target` within the pinned bar order
    /// (for drag-and-drop reordering in Settings → Tabs) without mutating `notch.tabCatalog.v1`.
    static func movingPin(
        _ id: NotchDestinationID,
        to target: NotchDestinationID,
        in current: [NotchDestinationID]
    ) -> [NotchDestinationID] {
        var copy = normalizePinned(current)
        guard id != target,
              let from = copy.firstIndex(of: id),
              let to = copy.firstIndex(of: target) else { return copy }
        let item = copy.remove(at: from)
        copy.insert(item, at: to)
        return copy
    }

    static func isPinnable(_ id: NotchDestinationID) -> Bool {
        id != .home && id != .fileBrowser
    }

    private static func normalizePinned(_ input: [NotchDestinationID]) -> [NotchDestinationID] {
        var result: [NotchDestinationID] = []
        var seen = Set<NotchDestinationID>()
        for id in input where isPinnable(id) && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    // MARK: - Single-Row Non-Scrolling Toolbar Plan

    struct ToolbarPlan: Equatable, Sendable {
        let showOverview: Bool
        let pinnedSlots: [NotchDestinationID]
        let overflowPinned: [NotchDestinationID]
        let maxPinnedSlots: Int
        let isAllHidden: Bool
    }

    static func maxPinnedSlots(isWide: Bool, wideLimit: Int = wideMaxPinnedSlots) -> Int {
        isWide ? clampedWidePinnedSlots(wideLimit) : narrowMaxPinnedSlots
    }

    static func toolbarPlan(
        isWide: Bool,
        catalog: NotchTabCatalogState,
        availability: NotchDestinationAvailability,
        pinned: [NotchDestinationID],
        wideLimit: Int = wideMaxPinnedSlots
    ) -> ToolbarPlan {
        let visible = catalog.visibleDestinations(availability: availability)
        let cap = maxPinnedSlots(isWide: isWide, wideLimit: wideLimit)
        let showOverview = catalog.isOpenable(.home, availability: availability)
        let openablePinned = normalizePinned(pinned).filter {
            catalog.isOpenable($0, availability: availability)
        }
        return ToolbarPlan(
            showOverview: showOverview,
            pinnedSlots: Array(openablePinned.prefix(cap)),
            overflowPinned: Array(openablePinned.dropFirst(cap)),
            maxPinnedSlots: cap,
            isAllHidden: visible.isEmpty
        )
    }

    /// The exact set of destinations currently shown permanently on the Dynamic Island bottom bar
    /// (`Overview` when visible + the pinned bar slots up to `wideLimit`). Used by the `Tools`
    /// drawer to avoid duplicating items that are already on the Notch bar.
    static func barDestinations(
        isWide: Bool,
        catalog: NotchTabCatalogState,
        availability: NotchDestinationAvailability,
        pinned: [NotchDestinationID],
        wideLimit: Int = wideMaxPinnedSlots
    ) -> Set<NotchDestinationID> {
        let plan = toolbarPlan(
            isWide: isWide,
            catalog: catalog,
            availability: availability,
            pinned: pinned,
            wideLimit: wideLimit
        )
        var onBar = Set(plan.pinnedSlots)
        if plan.showOverview {
            onBar.insert(.home)
        }
        return onBar
    }

    // MARK: - Catalog-Only Search (VI/EN, Diacritic-Insensitive + đ -> d)

    /// Normalizes Vietnamese/English text for catalog search:
    /// folds diacritics and case using `vi_VN`, plus explicit `đ`/`Đ` -> `d`.
    static func normalizeSearchText(_ text: String) -> String {
        let replaced = text
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "Đ", with: "d")
        let folded = replaced.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "vi_VN")
        )
        return folded
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Bilingual catalog aliases for all 31 baseline destinations (zero user data).
    static func aliases(for id: NotchDestinationID) -> [String] {
        switch id {
        case .home: return ["overview", "home", "dashboard", "tong quan", "trang chu"]
        case .files: return ["tray", "drop tray", "files", "shelf", "khay", "khay tha", "tep"]
        case .clipboard: return ["clipboard", "paste", "history", "copy", "bo nho tam"]
        case .capture: return ["screenshot", "capture", "screen", "ocr", "chup man hinh"]
        case .imageConvert: return ["image", "convert", "webp", "png", "jpg", "chuyen anh"]
        case .links: return ["links", "bookmarks", "urls", "lien ket"]
        case .nowPlaying: return ["now playing", "music", "media", "spotify", "song", "dang phat", "nhac"]
        case .audio: return ["audio", "volume", "sound", "speaker", "display", "brightness", "am thanh", "loa"]
        case .sounds: return ["ambient", "sounds", "white noise", "rain", "focus", "am nen"]
        case .mirror: return ["mirror", "camera", "webcam", "guong"]
        case .teleprompter: return ["teleprompter", "script", "prompt", "may nhac chu"]
        case .agents: return ["agents", "ai agents", "claude", "codex", "sessions", "agent ai"]
        case .aiUsage: return ["ai usage", "quota", "tokens", "claude", "codex", "antigravity", "gemini", "han muc ai"]
        case .localChat: return ["local chat", "chat", "llm", "ollama", "chat tren may"]
        case .message: return ["message", "local message", "notice", "tin nhan cuc bo"]
        case .feedback: return ["feedback", "bug", "report", "issue", "phan hoi"]
        case .calendar: return ["calendar", "events", "schedule", "meeting", "lich"]
        case .reminders: return ["reminders", "remind", "due", "nhac viec"]
        case .timer: return ["timer", "pomodoro", "stopwatch", "clock", "hydration", "water", "hen gio", "dong ho"]
        case .todos: return ["todos", "todo", "tasks", "checklist", "viec can lam"]
        case .system: return ["system", "cpu", "ram", "memory", "caffeine", "anti-sleep", "lid", "he thong"]
        case .units: return ["units", "converter", "currency", "measure", "doi don vi"]
        case .appUsage: return ["app usage", "screen time", "time tracking", "thoi luong ung dung"]
        case .shortcuts: return ["shortcuts", "apple shortcuts", "automation", "phim tat apple"]
        case .notes: return ["notes", "note", "memo", "ghi chu"]
        case .scratchpad: return ["scratchpad", "draft", "pad", "ban nhap"]
        case .emoji: return ["emoji", "symbols", "picker", "bieu tuong"]
        case .weather: return ["weather", "forecast", "temperature", "thoi tiet"]
        case .stocks: return ["stocks", "market", "ticker", "shares", "chung khoan"]
        case .revenue: return ["revenue", "sales", "mrr", "income", "doanh thu"]
        case .websiteAnalytics: return ["analytics", "website", "traffic", "visitors", "phan tich web"]
        case .fileBrowser: return ["file browser", "finder", "trinh duyet tep"]
        }
    }

    static func matches(_ id: NotchDestinationID, query: String) -> Bool {
        let normalizedQuery = normalizeSearchText(query)
        guard !normalizedQuery.isEmpty else { return true }

        var haystacks: [String] = [
            normalizeSearchText(id.titleKey),
            normalizeSearchText(id.rawValue)
        ]
        if !id.shortcutKey.isEmpty {
            haystacks.append(normalizeSearchText(id.shortcutKey))
        }
        if !id.digitKey.isEmpty {
            haystacks.append(normalizeSearchText(id.digitKey))
        }
        haystacks.append(contentsOf: aliases(for: id).map(normalizeSearchText))

        let tokens = normalizedQuery.split(separator: " ").map(String.init)
        return tokens.allSatisfy { token in
            haystacks.contains { $0.contains(token) }
        }
    }

    // MARK: - Directory Snapshot & Keyboard Selection

    struct UnreadyEntry: Equatable, Identifiable, Sendable {
        let id: NotchDestinationID
        let readiness: NotchDestinationReadiness

        var statusTitleKey: String {
            switch readiness {
            case .featureDisabled: return "Chưa bật"
            case .unconfigured: return "Chưa kết nối"
            case .ready: return "Tắt"
            }
        }

        var settingsTarget: String? {
            id.settingsTarget(for: readiness)
        }
    }

    struct DirectorySection: Equatable, Identifiable, Sendable {
        let id: String
        let titleKey: String
        let items: [NotchDestinationID]
        let isPinnedSection: Bool
    }

    enum NavigableItem: Equatable, Identifiable, Sendable {
        case openable(NotchDestinationID, inPinnedSection: Bool)
        case unready(UnreadyEntry)

        var id: String {
            switch self {
            case .openable(let dest, let inPinned):
                return "\(inPinned ? "pinned" : "group"):\(dest.rawValue)"
            case .unready(let entry):
                return "unready:\(entry.id.rawValue)"
            }
        }

        var destinationID: NotchDestinationID {
            switch self {
            case .openable(let dest, _): return dest
            case .unready(let entry): return entry.id
            }
        }
    }

    struct DirectorySnapshot: Equatable, Sendable {
        let query: String
        let pinnedItems: [NotchDestinationID]
        let groupSections: [DirectorySection]
        let filteredOpenable: [NotchDestinationID]
        let unreadyItems: [UnreadyEntry]
        let isAllHidden: Bool
        let allOpenableOnBar: Bool

        var isSearching: Bool {
            !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var navigableItems: [NavigableItem] {
            var list: [NavigableItem] = []
            if !isSearching {
                list.append(contentsOf: pinnedItems.map { .openable($0, inPinnedSection: true) })
            }
            for section in groupSections {
                list.append(contentsOf: section.items.map { .openable($0, inPinnedSection: false) })
            }
            list.append(contentsOf: unreadyItems.map { .unready($0) })
            return list
        }
    }

    static func directorySnapshot(
        query: String,
        catalog: NotchTabCatalogState,
        availability: NotchDestinationAvailability,
        pinned: [NotchDestinationID],
        excluding: Set<NotchDestinationID> = []
    ) -> DirectorySnapshot {
        let enabledEntries = catalog.entries.filter(\.enabled)
        let allOpenableSet = Set(catalog.visibleDestinations(availability: availability))
        let openableSet = excluding.isEmpty ? allOpenableSet : allOpenableSet.subtracting(excluding)
        let unreadyAll: [UnreadyEntry] = enabledEntries.compactMap { entry in
            guard !availability.canOpen(entry.id) else { return nil }
            return UnreadyEntry(id: entry.id, readiness: availability.readiness(for: entry.id))
        }

        let searching = !normalizeSearchText(query).isEmpty
        let pinnedItems: [NotchDestinationID] = (searching || !excluding.isEmpty)
            ? []
            : normalizePinned(pinned).filter { openableSet.contains($0) }

        var sections: [DirectorySection] = []
        var filteredOpenable: [NotchDestinationID] = []

        for group in NotchToolsDirectoryGroup.allCases {
            let ids = group.destinationIDs.filter { id in
                guard openableSet.contains(id) else { return false }
                return searching ? matches(id, query: query) : true
            }
            guard !ids.isEmpty else { continue }
            sections.append(
                DirectorySection(
                    id: group.rawValue,
                    titleKey: group.titleKey,
                    items: ids,
                    isPinnedSection: false
                )
            )
            filteredOpenable.append(contentsOf: ids)
        }

        let filteredUnready = searching
            ? unreadyAll.filter { matches($0.id, query: query) }
            : unreadyAll

        return DirectorySnapshot(
            query: query,
            pinnedItems: pinnedItems,
            groupSections: sections,
            filteredOpenable: filteredOpenable,
            unreadyItems: filteredUnready,
            isAllHidden: allOpenableSet.isEmpty && unreadyAll.isEmpty,
            allOpenableOnBar: !allOpenableSet.isEmpty && openableSet.isEmpty && unreadyAll.isEmpty
        )
    }

    static func clampedSelectionIndex(_ current: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0, min(current, count - 1))
    }

    static func movedSelectionIndex(_ current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let base = clampedSelectionIndex(current, count: count)
        return ((base + delta) % count + count) % count
    }
}
