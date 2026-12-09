import Foundation
import AppKit
import Observation

/// Engine "Tìm nhanh" của Bảng lệnh toàn cục (chuẩn TinyCast) và trang Tìm kiếm:
/// - Pha 1 (< 0,3 ms trong RAM, không chặn Main Thread):
///   Phép tính / đổi đơn vị / hệ cơ số · Liên kết nhanh (có `{query}`) · Ứng dụng (đã lập chỉ mục nền)
///   · Lệnh hệ thống & cửa sổ kiểu TinyCast · Cửa sổ đang mở · Đoạn văn bản nhanh · Clipboard · Trang cài đặt XFinder
///   · Lệnh động (mở URL trực tiếp, `> chạy lệnh Terminal`, tìm trên Google).
/// - Trạng thái rỗng (`prepareForOpen`): hiển thị ngay ứng dụng hay dùng / đang chạy + lệnh nhanh.
/// - Pha 2 (debounce 120ms, nền): tập tin qua Spotlight (`NSMetadataQuery`), nối thêm mượt mà.
@MainActor @Observable
final class QuickSearchEngine {
    static let shared = QuickSearchEngine()

    private(set) var results: [QuickSearchResult] = []
    private(set) var isSearching = false
    private(set) var activeScope: QuickSearchScope = .all(query: "")

    @ObservationIgnored private var fileSearchTask: Task<Void, Never>?
    @ObservationIgnored private var activeQuery = ""
    @ObservationIgnored private var frecency: [String: QuickSearchRankingRules.Record]
    @ObservationIgnored private var pasteTargetPID: pid_t?
    @ObservationIgnored private var openWindowsSnapshot: [WindowManager.WindowInfo] = []

    private struct IndexedSettingsItem {
        let destination: SidebarDestination
        let titleFolded: String
        let initials: String
        let alternatesFolded: [String]
    }

    private struct IndexedCommand {
        let id: String
        let titleKey: String
        let subtitleKey: String
        let symbol: String
        let foldedTitle: String
        let initials: String
        let aliasesFolded: [String]
        let isQuickSuggestion: Bool
        let run: @MainActor () -> Void
    }

    @ObservationIgnored private lazy var settingsIndex: [IndexedSettingsItem] = QuickSearchEngine.buildSettingsIndex()
    @ObservationIgnored private lazy var commandIndex: [IndexedCommand] = QuickSearchEngine.buildCommandIndex()

    private init() {
        let data = UserDefaults.standard.data(forKey: QuickSearchRankingRules.storageKey) ?? Data()
        self.frecency = QuickSearchRankingRules.decode(data)
    }

    /// Chuẩn bị ngay khi mở bảng lệnh toàn cục: giữ lại PID app trước đó để dán trực tiếp,
    /// chụp danh sách cửa sổ đang mở một lần và nạp gợi ý tức thì cho ô tìm rỗng.
    func prepareForOpen(previousAppPID: pid_t?) {
        pasteTargetPID = previousAppPID
        openWindowsSnapshot = WindowManager.listWindows().filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.ownerPID != ProcessInfo.processInfo.processIdentifier
        }
        AppLauncher.shared.warmUpInBackground()
        loadZeroQuery()
    }

    func loadZeroQuery() {
        fileSearchTask?.cancel()
        activeQuery = ""
        activeScope = .all(query: "")
        isSearching = false

        let now = Date().timeIntervalSince1970
        let topApps = AppLauncher.shared.zeroQueryApps(frecency: frecency, now: now, limit: 6)
        let quickCmds = activeCommands
            .filter(\.isQuickSuggestion)
            .prefix(3)
            .map { makeCommandResult($0, matchScore: 600) }
        results = topApps + quickCmds
    }

    func search(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        fileSearchTask?.cancel()
        activeQuery = trimmed

        let scope = QuickSearchScope.parse(trimmed)
        activeScope = scope

        guard !trimmed.isEmpty else {
            // Khi dùng trong trang Cài đặt (pasteTargetPID == nil), để trống; trong bảng lệnh nổi, hiện gợi ý.
            if QuickSearchPanelController.shared.isOpen {
                loadZeroQuery()
            } else {
                results = []
                isSearching = false
            }
            return
        }

        let targetPID = pasteTargetPID
        let pasteClosure: (@Sendable (String) -> Void)?
        if let pid = targetPID {
            pasteClosure = { @Sendable text in
                Task { @MainActor in
                    _ = ClipboardPasteEngine.pasteText(text, to: pid)
                }
            }
        } else {
            pasteClosure = nil
        }

        switch scope {
        case .shell(let cmd):
            isSearching = false
            if cmd.isEmpty {
                results = [
                    QuickSearchResult(
                        type: .command,
                        title: L10n.t("Chạy lệnh trong Terminal"),
                        subtitle: L10n.t("Gõ lệnh sau dấu > rồi nhấn ↵ (ví dụ: > ls -la)"),
                        symbolOverride: "terminal.fill",
                        matchScore: 950,
                        primaryActionLabelKey: "Mở",
                        action: { Self.openTerminalOnly() }
                    ),
                ]
            } else {
                results = [
                    QuickSearchResult(
                        type: .command,
                        title: "\(L10n.t("Chạy lệnh: "))\(cmd)",
                        subtitle: L10n.t("Mở Terminal và thực thi lệnh này"),
                        symbolOverride: "terminal.fill",
                        matchScore: 1000,
                        primaryActionLabelKey: "Chạy",
                        secondaryActionLabelKey: "Sao chép",
                        copyValue: cmd,
                        action: { Self.runInTerminal(command: cmd) },
                        secondaryAction: {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(cmd, forType: .string)
                        }
                    ),
                ]
            }
            return

        case .apps(let subQuery):
            isSearching = false
            if subQuery.isEmpty {
                results = AppLauncher.shared.zeroQueryApps(
                    frecency: frecency,
                    now: Date().timeIntervalSince1970,
                    limit: 12
                )
            } else {
                results = rankComposite(AppLauncher.shared.search(query: subQuery, limit: 12))
            }
            return

        case .commands(let subQuery):
            isSearching = false
            if subQuery.isEmpty {
                results = activeCommands.prefix(12).map { makeCommandResult($0, matchScore: 700) }
            } else {
                results = rankComposite(searchCommands(query: subQuery, limit: 12))
            }
            return

        case .clipboard(let subQuery):
            isSearching = false
            results = searchClipboardHistory(query: subQuery, targetPID: targetPID, limit: 12)
            return

        case .files(let subQuery):
            results = []
            guard subQuery.count >= 2 else {
                isSearching = false
                return
            }
            scheduleFileSearch(query: subQuery, prefixResults: [], rawActiveQuery: trimmed, limit: 15)
            return

        case .all(let q):
            let calc = Calculator.shared.evaluate(query: q, pasteHandler: pasteClosure).map { [$0] } ?? []
            let links = Quicklinks.shared.search(query: q)
            let apps = AppLauncher.shared.search(query: q, limit: 8)
            let commands = searchCommands(query: q, limit: 6)
            let windows = searchOpenWindows(query: q, limit: 4)
            let snippets = TextSnippetStore.shared.quickSearchResults(query: q, pasteTargetPID: targetPID)
            let settingsPages = searchSettingsPages(query: q, limit: 4)

            var directURLRow: [QuickSearchResult] = []
            if let directURL = QuickSearchQuicklinkRules.directBrowserURL(for: q) {
                directURLRow = [
                    QuickSearchResult(
                        type: .quicklink,
                        title: L10n.t("Mở trong trình duyệt"),
                        subtitle: directURL.absoluteString,
                        symbolOverride: "safari.fill",
                        matchScore: 980,
                        primaryActionLabelKey: "Mở",
                        copyValue: directURL.absoluteString,
                        action: { NSWorkspace.shared.open(directURL) }
                    ),
                ]
            }

            let rankedLocal = rankComposite(directURLRow + links + apps + commands + windows + snippets + settingsPages)
            var combined = calc + rankedLocal

            // Dynamic fallback (TinyCast style): tìm trên Google ở cuối khi không có phép tính/URL thuần.
            if q.count >= 2 && directURLRow.isEmpty && calc.isEmpty {
                if let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                   let searchURL = URL(string: "https://www.google.com/search?q=\(encoded)") {
                    combined.append(QuickSearchResult(
                        type: .quicklink,
                        title: "\(L10n.t("Tìm trên Google: "))\(q)",
                        subtitle: searchURL.absoluteString,
                        symbolOverride: "globe",
                        matchScore: 100,
                        primaryActionLabelKey: "Mở",
                        copyValue: searchURL.absoluteString,
                        action: { NSWorkspace.shared.open(searchURL) }
                    ))
                }
            }

            results = combined

            guard q.count >= 2 else {
                isSearching = false
                return
            }
            scheduleFileSearch(query: q, prefixResults: combined, rawActiveQuery: trimmed, limit: 8)
        }
    }

    private func scheduleFileSearch(query: String, prefixResults: [QuickSearchResult], rawActiveQuery: String, limit: Int) {
        isSearching = true
        fileSearchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }

            let fileResults = await FileSearch.shared.search(query: query, limit: limit)
            guard !Task.isCancelled, let self, self.activeQuery == rawActiveQuery else { return }

            if !fileResults.isEmpty {
                let rankedFiles = self.rankComposite(fileResults)
                // Đặt kết quả tệp ngay trước fallback "Tìm trên Google" nếu có.
                if let last = prefixResults.last, last.matchScore == 100 {
                    var merged = Array(prefixResults.dropLast())
                    merged.append(contentsOf: rankedFiles)
                    merged.append(last)
                    self.results = merged
                } else {
                    self.results = prefixResults + rankedFiles
                }
            }
            self.isSearching = false
        }
    }

    func recordExecution(of result: QuickSearchResult) {
        guard result.type != .calculator, result.matchScore > 100 else { return }
        let key = QuickSearchRankingRules.itemKey(
            typeRawValue: result.type.rawValue,
            title: result.title,
            subtitle: result.subtitle
        )
        let now = Date().timeIntervalSince1970
        frecency = QuickSearchRankingRules.recording(key: key, in: frecency, now: now)
        UserDefaults.standard.set(QuickSearchRankingRules.encode(frecency), forKey: QuickSearchRankingRules.storageKey)
    }

    func clear() {
        fileSearchTask?.cancel()
        activeQuery = ""
        activeScope = .all(query: "")
        results = []
        isSearching = false
    }

    // MARK: - Unified Composite Ranking

    private func rankComposite(_ items: [QuickSearchResult]) -> [QuickSearchResult] {
        guard items.count > 1 else { return items }
        let now = Date().timeIntervalSince1970
        let scored: [(index: Int, total: Double)] = items.enumerated().map { idx, item in
            let key = QuickSearchRankingRules.itemKey(
                typeRawValue: item.type.rawValue,
                title: item.title,
                subtitle: item.subtitle
            )
            let total = QuickSearchRankingRules.compositeScore(
                matchScore: item.matchScore,
                typeBoost: item.type.priorityBoost,
                frecencyRecord: frecency[key],
                isRunning: item.isRunning,
                now: now
            )
            return (idx, total)
        }
        return scored.sorted { lhs, rhs in
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            return lhs.index < rhs.index
        }.map { items[$0.index] }
    }

    // MARK: - Pre-Indexed Settings Pages

    private static func buildSettingsIndex() -> [IndexedSettingsItem] {
        SidebarDestination.allCases.map { dest in
            let titleVI = dest.titleVI
            let titleEN = L10n.english(dest.titleKey)
            var alts: [String] = [
                QuickSearchMatcher.fold(titleEN),
                QuickSearchMatcher.fold(dest.rawValue),
            ]
            for k in dest.searchAlsoKeys {
                alts.append(QuickSearchMatcher.fold(k))
                alts.append(QuickSearchMatcher.fold(L10n.english(k)))
            }
            for kw in SettingsSearchIndex.keywords(for: dest) {
                alts.append(QuickSearchMatcher.fold(kw))
            }
            return IndexedSettingsItem(
                destination: dest,
                titleFolded: QuickSearchMatcher.fold(titleVI),
                initials: QuickSearchMatcher.initials(of: titleVI),
                alternatesFolded: alts
            )
        }
    }

    private func searchSettingsPages(query: String, limit: Int) -> [QuickSearchResult] {
        let qFold = QuickSearchMatcher.fold(query)
        guard !qFold.isEmpty else { return [] }
        var hits: [(Int, SidebarDestination)] = []
        for entry in settingsIndex {
            guard let s = QuickSearchMatcher.bestScore(
                queryFolded: qFold,
                primaryFolded: entry.titleFolded,
                primaryInitials: entry.initials,
                alternatesFolded: entry.alternatesFolded
            ) else { continue }
            hits.append((s, entry.destination))
        }
        hits.sort { $0.0 > $1.0 }
        return hits.prefix(limit).map { score, dest in
            let hint = SettingsSearchIndex.firstMatchedKeyword(for: dest, query: query)
            return QuickSearchResult(
                type: .settingsPage,
                title: dest.titleVI,
                subtitle: hint ?? L10n.t("Cài đặt XFinder"),
                symbolOverride: "gearshape.fill",
                matchScore: score,
                primaryActionLabelKey: "Mở",
                action: {
                    Task { @MainActor in
                        AppState.shared.navigate(to: dest)
                        AppState.shared.bringMainWindowFront()
                    }
                }
            )
        }
    }

    // MARK: - Live Open Windows Switcher (TinyCast "Switch Windows")

    private func searchOpenWindows(query: String, limit: Int) -> [QuickSearchResult] {
        guard !openWindowsSnapshot.isEmpty else { return [] }
        let qFold = QuickSearchMatcher.fold(query)
        guard qFold.count >= 2 else { return [] }
        var hits: [(Int, WindowManager.WindowInfo)] = []
        for win in openWindowsSnapshot {
            let titleFold = QuickSearchMatcher.fold(win.title)
            let ownerFold = QuickSearchMatcher.fold(win.ownerName)
            guard let s = QuickSearchMatcher.bestScore(
                queryFolded: qFold,
                primaryFolded: titleFold,
                primaryInitials: QuickSearchMatcher.initials(of: win.title),
                alternatesFolded: [ownerFold]
            ) else { continue }
            hits.append((s, win))
        }
        hits.sort { $0.0 > $1.0 }
        return hits.prefix(limit).map { score, win in
            let appIcon: NSImage? = NSRunningApplication(processIdentifier: win.ownerPID)?.bundleURL.map {
                AppLauncher.shared.cachedIcon(forPath: $0.path)
            }
            return QuickSearchResult(
                type: .window,
                title: win.title,
                subtitle: win.ownerName,
                icon: appIcon,
                symbolOverride: "macwindow",
                matchScore: score,
                isRunning: true,
                primaryActionLabelKey: "Chuyển tới",
                action: {
                    _ = WindowManager.raiseWindow(win)
                }
            )
        }
    }

    // MARK: - Inline Clipboard History Search (`clip <query>`)

    private func searchClipboardHistory(query: String, targetPID: pid_t?, limit: Int) -> [QuickSearchResult] {
        let qFold = QuickSearchMatcher.fold(query)
        let records = ClipboardManager.shared.visibleHistory.filter { !$0.isLocked }
        var out: [QuickSearchResult] = []
        for rec in records {
            let rawText = (rec.textSnippet ?? rec.ocrText ?? rec.metadata["filename"] ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }
            let score: Int
            if qFold.isEmpty {
                score = 700
            } else {
                let textFold = QuickSearchMatcher.fold(rawText)
                let appFold = QuickSearchMatcher.fold(rec.sourceAppName ?? "")
                guard let s = QuickSearchMatcher.bestScore(
                    queryFolded: qFold,
                    primaryFolded: textFold,
                    primaryInitials: "",
                    alternatesFolded: [appFold]
                ) else { continue }
                score = s
            }
            let title = String(rawText.prefix(80))
            let subtitle = rec.sourceAppName ?? L10n.t("Clipboard")
            out.append(QuickSearchResult(
                type: .clipboard,
                title: title,
                subtitle: subtitle,
                icon: ClipboardAppIcon.icon(forBundleID: rec.sourceBundleID),
                symbolOverride: "doc.on.clipboard",
                matchScore: score,
                primaryActionLabelKey: targetPID != nil ? "Dán ngay" : "Sao chép",
                secondaryActionLabelKey: targetPID != nil ? "Sao chép" : nil,
                copyValue: rawText,
                action: {
                    Task { @MainActor in
                        if let pid = targetPID, ClipboardPasteEngine.paste(record: rec, to: pid) {
                            return
                        }
                        _ = ClipboardPasteEngine.writeToPasteboard(record: rec)
                    }
                },
                secondaryAction: targetPID != nil ? {
                    Task { @MainActor in
                        _ = ClipboardPasteEngine.writeToPasteboard(record: rec)
                    }
                } : nil
            ))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: - Built-In TinyCast Commands Catalog

    /// Filters out commands whose backing feature is temporarily switched off (e.g. File Browser).
    private var activeCommands: [IndexedCommand] {
        let browserOn = BrowserSettings.isEnabled
        return browserOn ? commandIndex : commandIndex.filter { $0.id != "browser.open" }
    }

    private func searchCommands(query: String, limit: Int) -> [QuickSearchResult] {
        let qFold = QuickSearchMatcher.fold(query)
        guard !qFold.isEmpty else { return [] }
        var hits: [(Int, IndexedCommand)] = []
        for cmd in activeCommands {
            guard let s = QuickSearchMatcher.bestScore(
                queryFolded: qFold,
                primaryFolded: cmd.foldedTitle,
                primaryInitials: cmd.initials,
                alternatesFolded: cmd.aliasesFolded
            ) else { continue }
            hits.append((s, cmd))
        }
        hits.sort { $0.0 > $1.0 }
        return hits.prefix(limit).map { makeCommandResult($0.1, matchScore: $0.0) }
    }

    private func makeCommandResult(_ cmd: IndexedCommand, matchScore: Int) -> QuickSearchResult {
        QuickSearchResult(
            type: .command,
            title: L10n.t(cmd.titleKey),
            subtitle: L10n.t(cmd.subtitleKey),
            symbolOverride: cmd.symbol,
            matchScore: matchScore,
            primaryActionLabelKey: "Chạy",
            action: {
                Task { @MainActor in cmd.run() }
            }
        )
    }

    private static func buildCommandIndex() -> [IndexedCommand] {
        var list: [IndexedCommand] = []

        func add(
            id: String,
            titleKey: String,
            subtitleKey: String,
            symbol: String,
            aliases: [String],
            quick: Bool = false,
            run: @escaping @MainActor () -> Void
        ) {
            let titleVI = L10n.t(titleKey)
            let titleEN = L10n.english(titleKey)
            let folded = QuickSearchMatcher.fold(titleVI)
            let initials = QuickSearchMatcher.initials(of: titleVI)
            let allAliases = ([titleEN] + aliases).map { QuickSearchMatcher.fold($0) }.filter { !$0.isEmpty }
            list.append(IndexedCommand(
                id: id,
                titleKey: titleKey,
                subtitleKey: subtitleKey,
                symbol: symbol,
                foldedTitle: folded,
                initials: initials,
                aliasesFolded: allAliases,
                isQuickSuggestion: quick,
                run: run
            ))
        }

        // 1. Productivity & TinyCast Core Screens
        add(
            id: "clipboard.history",
            titleKey: "Mở Lịch sử Clipboard",
            subtitleKey: "Xem và dán nhanh nội dung vừa sao chép",
            symbol: "doc.on.clipboard.fill",
            aliases: ["clipboard history", "paste history", "clip"],
            quick: true
        ) {
            ClipboardShelfController.shared.hotkeyPressed()
        }

        add(
            id: "system.darkmode",
            titleKey: "Chuyển giao diện Sáng / Tối",
            subtitleKey: "Đổi nhanh chế độ nền của toàn bộ macOS",
            symbol: "circle.lefthalf.filled",
            aliases: ["toggle dark mode", "light mode", "dark mode", "appearance", "theme"],
            quick: true
        ) {
            Task { @MainActor in
                let target: SystemControls.AppearanceMode = SystemControls.isDarkMode() ? .light : .dark
                _ = await SystemControls.setAppearance(target)
            }
        }

        add(
            id: "notch.toggle",
            titleKey: "Mở / đóng Dynamic Island (Notch)",
            subtitleKey: "Bật hoặc thu gọn bề mặt Dynamic Island của XFinder",
            symbol: "rectangle.topthird.inset.filled",
            aliases: ["notch", "dynamic island", "toggle notch", "island", "tai tho"],
            quick: true
        ) {
            NotchSurfaceController.shared.toggleNotchFromHotkey()
        }

        add(
            id: "browser.open",
            titleKey: "Mở Trình duyệt tệp",
            subtitleKey: "Mở cửa sổ trình duyệt tệp hai ngăn của XFinder",
            symbol: "folder.fill",
            aliases: ["file browser", "finder", "files", "explorer"],
            quick: true
        ) {
            BrowserWindowController.shared.openWindow(path: nil)
        }

        add(
            id: "notes.show",
            titleKey: "Mở Ghi chú cạnh màn hình",
            subtitleKey: "Hiện hoặc ẩn ghi chú nhanh bên cạnh màn hình",
            symbol: "note.text",
            aliases: ["show notes", "notes", "edge notes", "ghi chu"]
        ) {
            EdgeNotesController.shared.summon()
        }

        add(
            id: "notes.create",
            titleKey: "Tạo ghi chú mới",
            subtitleKey: "Tạo ngay một ghi chú trống trong XFinder",
            symbol: "square.and.pencil",
            aliases: ["create note", "new note", "tao ghi chu"]
        ) {
            EdgeNotesController.shared.createNote()
        }

        add(
            id: "notch.scratchpad",
            titleKey: "Mở Giấy nháp trên Notch",
            subtitleKey: "Viết nhanh ghi chú tạm ngay trên Dynamic Island",
            symbol: "pencil.and.outline",
            aliases: ["scratchpad", "giay nhap", "quick note"]
        ) {
            NotchSurfaceController.shared.openExtraModule(.scratchpad)
        }

        add(
            id: "notch.emoji",
            titleKey: "Tìm Emoji & Ký tự",
            subtitleKey: "Mở bảng chọn Emoji và biểu tượng trên Notch",
            symbol: "face.smiling",
            aliases: ["search emoji", "emoji", "symbols", "bieu tuong"]
        ) {
            NotchSurfaceController.shared.openExtraModule(.emoji)
        }

        add(
            id: "calendar.schedule",
            titleKey: "Xem Lịch & Cuộc họp hôm nay",
            subtitleKey: "Mở trang Lịch trên Notch",
            symbol: "calendar",
            aliases: ["my schedule", "calendar", "meetings", "lich"]
        ) {
            NotchSurfaceController.shared.reveal(page: .calendar)
        }

        add(
            id: "calendar.join",
            titleKey: "Tham gia cuộc họp tiếp theo",
            subtitleKey: "Mở liên kết cuộc họp gần nhất trong Lịch",
            symbol: "video.fill",
            aliases: ["join next meeting", "join meeting", "zoom", "meet"]
        ) {
            let now = Date()
            if let next = CalendarGlanceMonitor.shared.events.first(where: { $0.end > now && $0.url != nil }),
               let url = next.url {
                NSWorkspace.shared.open(url)
            } else {
                NotchSurfaceController.shared.reveal(page: .calendar)
            }
        }

        add(
            id: "notch.agents",
            titleKey: "Mở Phiên AI Agent trên Notch",
            subtitleKey: "Theo dõi và duyệt quyền Claude Code, Codex, Gemini, Antigravity",
            symbol: "sparkles",
            aliases: ["ai agents", "claude", "codex", "gemini", "agent"]
        ) {
            NotchSurfaceController.shared.reveal(page: .agents)
        }

        add(
            id: "system.uninstaller",
            titleKey: "Gỡ ứng dụng sạch",
            subtitleKey: "Mở trình quét và gỡ sạch tệp rác ứng dụng",
            symbol: "trash.slash",
            aliases: ["uninstall apps", "app cleaner", "go ung dung"]
        ) {
            AppState.shared.navigate(to: .uninstaller)
            AppState.shared.bringMainWindowFront()
        }

        add(
            id: "system.devicehub",
            titleKey: "Mở Liên kết thiết bị (DeviceHub)",
            subtitleKey: "Gửi tệp Ferret / LocalSend và ghép đôi điện thoại",
            symbol: "laptopcomputer.and.iphone",
            aliases: ["device hub", "ferret", "localsend", "airdrop"]
        ) {
            AppState.shared.navigate(to: .deviceHub)
            AppState.shared.bringMainWindowFront()
        }

        add(
            id: "xfinder.settings",
            titleKey: "Mở Cài đặt XFinder",
            subtitleKey: "Đưa cửa sổ cấu hình XFinder lên phía trước",
            symbol: "gearshape.fill",
            aliases: ["xfinder settings", "preferences", "settings"]
        ) {
            AppState.shared.bringMainWindowFront()
        }

        // 2. Capture Modes (TinyCast / Raycast quick capture)
        let captureAliases: [CaptureMode: [String]] = [
            .area: ["screenshot area", "capture area", "snip"],
            .window: ["screenshot window", "capture window"],
            .fullscreen: ["screenshot fullscreen", "full screen capture"],
            .areaAnnotate: ["screenshot annotate", "markup"],
            .text: ["ocr", "extract text", "copy text from screen"],
            .color: ["color picker", "eyedropper", "hex color"],
            .scrolling: ["scrolling capture", "long screenshot"],
        ]
        for mode in CaptureMode.allCases {
            add(
                id: "capture.\(mode.rawValue)",
                titleKey: mode.titleKey,
                subtitleKey: mode.descriptionKey,
                symbol: mode.symbol,
                aliases: captureAliases[mode] ?? ["capture", "screenshot"]
            ) {
                CaptureController.shared.capture(mode)
            }
        }

        // 3. System Controls (Lock, Sleep, Caffeine, Cleaning, Mute, Empty Trash, Restart Finder)
        add(
            id: "system.caffeine",
            titleKey: "Bật / Tắt Chống ngủ (Caffeine)",
            subtitleKey: "Giữ màn hình và máy Mac luôn thức",
            symbol: "cup.and.saucer.fill",
            aliases: ["keep awake", "caffeine", "prevent sleep", "chong ngu"]
        ) {
            if CaffeineController.shared.isActive {
                CaffeineController.shared.deactivate()
            } else {
                CaffeineController.shared.activate(duration: .indefinite)
            }
        }

        add(
            id: "system.cleaning",
            titleKey: "Chế độ lau bàn phím",
            subtitleKey: "Tạm khoá phím bấm để vệ sinh bàn phím (Esc 5 lần để mở)",
            symbol: "keyboard.badge.ellipsis",
            aliases: ["cleaning mode", "lock keyboard", "lau ban phim"]
        ) {
            if CleaningModeController.shared.isActive {
                CleaningModeController.shared.stop()
            } else {
                CleaningModeController.shared.start()
            }
        }

        add(
            id: "system.mute",
            titleKey: "Tắt / Bật tiếng hệ thống",
            subtitleKey: "Đảo trạng thái âm thanh đầu ra mặc định",
            symbol: "speaker.slash.fill",
            aliases: ["toggle mute", "mute", "unmute", "sound"]
        ) {
            SystemControls.setMuted(!SystemControls.isMuted())
        }

        add(
            id: "system.lock",
            titleKey: "Khoá màn hình",
            subtitleKey: "Khoá ngay phiên đăng nhập macOS",
            symbol: "lock.fill",
            aliases: ["lock screen", "lock mac", "khoa man hinh"]
        ) {
            Self.lockScreenNow()
        }

        add(
            id: "system.sleep",
            titleKey: "Đưa máy Mac vào chế độ ngủ",
            subtitleKey: "Cho máy Mac ngủ ngay lập tức",
            symbol: "moon.zzz.fill",
            aliases: ["sleep", "sleep mac", "ngu"]
        ) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            proc.arguments = ["sleepnow"]
            try? proc.run()
        }

        add(
            id: "system.emptyTrash",
            titleKey: "Dọn Thùng rác",
            subtitleKey: "Hỏi xác nhận trước khi làm trống Thùng rác macOS",
            symbol: "trash.fill",
            aliases: ["empty trash", "clear trash", "don thung rac"]
        ) {
            Self.emptyTrashWithConfirmation()
        }

        add(
            id: "system.restartFinder",
            titleKey: "Khởi động lại Finder",
            subtitleKey: "Làm mới tiến trình Finder khi bị treo hoặc lệch hiển thị",
            symbol: "arrow.clockwise.circle.fill",
            aliases: ["restart finder", "relaunch finder", "killall finder"]
        ) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            proc.arguments = ["Finder"]
            try? proc.run()
        }

        add(
            id: "clipboard.clear",
            titleKey: "Xoá nội dung Clipboard hiện tại",
            subtitleKey: "Làm trống bộ nhớ tạm hệ thống ngay lập tức",
            symbol: "eraser.fill",
            aliases: ["clear clipboard", "xoa clipboard"]
        ) {
            NSPasteboard.general.clearContents()
        }

        // 4. Window Management Commands (16 TinyCast-style Window Snap Actions)
        let snapAliases: [SnapLayout.Target: [String]] = [
            .leftHalf: ["window left half", "left half", "snap left", "cua so trai"],
            .rightHalf: ["window right half", "right half", "snap right", "cua so phai"],
            .topHalf: ["window top half", "top half", "snap top"],
            .bottomHalf: ["window bottom half", "bottom half", "snap bottom"],
            .topLeft: ["window top left", "top left quarter"],
            .topRight: ["window top right", "top right quarter"],
            .bottomLeft: ["window bottom left", "bottom left quarter"],
            .bottomRight: ["window bottom right", "bottom right quarter"],
            .maximize: ["window maximize", "maximize", "full screen", "phong to"],
            .center: ["window center", "center window", "can giua"],
            .leftThird: ["window first third", "left third"],
            .centerThird: ["window center third", "middle third"],
            .rightThird: ["window last third", "right third"],
            .leftTwoThirds: ["window first two thirds", "left two thirds"],
            .rightTwoThirds: ["window last two thirds", "right two thirds"],
            .focus: ["window focus", "center 60"],
        ]
        for target in SnapLayout.Target.allCases {
            add(
                id: "window.\(target.rawValue)",
                titleKey: target.titleKey,
                subtitleKey: "Gắn cửa sổ đang dùng vào bố cục này",
                symbol: "macwindow.on.rectangle",
                aliases: snapAliases[target] ?? ["window", "snap"]
            ) {
                _ = WindowManager.snapFrontmost(to: target)
            }
        }

        return list
    }

    // MARK: - Safe System Action Helpers

    private static func lockScreenNow() {
        typealias LockFn = @convention(c) () -> Void
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(handle, "SACLockScreenImmediate") {
            let fn = unsafeBitCast(sym, to: LockFn.self)
            fn()
        }
    }

    private static func emptyTrashWithConfirmation() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("Dọn sạch Thùng rác?")
        alert.informativeText = L10n.t("Các tệp trong Thùng rác sẽ bị xoá vĩnh viễn và không thể khôi phục.")
        alert.addButton(withTitle: L10n.t("Dọn Thùng rác"))
        alert.addButton(withTitle: L10n.t("Hủy"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "tell application \"Finder\" to empty trash"]
            try? p.run()
        }
    }

    private static func openTerminalOnly() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
        }
    }

    /// Runs a user-entered shell command inside Terminal.app via `XFINDER_SHELL_CMD` environment variable
    /// (zero AppleScript string injection; falls back cleanly to clipboard + opening Terminal if Automation denied).
    private static func runInTerminal(command: String) {
        let script = """
        set cmd to system attribute "XFINDER_SHELL_CMD"
        tell application "Terminal"
            activate
            do script cmd
        end tell
        """
        Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-"]
            var env = ProcessInfo.processInfo.environment
            env["XFINDER_SHELL_CMD"] = command
            p.environment = env
            let inPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                try? inPipe.fileHandleForWriting.write(contentsOf: Data(script.utf8))
                try? inPipe.fileHandleForWriting.close()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    await MainActor.run {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(command, forType: .string)
                        Self.openTerminalOnly()
                    }
                }
            } catch {
                await MainActor.run {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(command, forType: .string)
                    Self.openTerminalOnly()
                }
            }
        }
    }
}
