import Foundation
import Observation

/// Engine "Tìm nhanh" của bảng lệnh toàn cục và trang Tìm kiếm:
/// - Pha 1 (0ms tức thì, trong bộ nhớ): quicklink · snippet · trang cài đặt · ứng dụng · phép tính,
///   sắp xếp tăng ưu tiên theo frecency (`QuickSearchRankingRules`).
/// - Pha 2 (debounce 120ms, nền): tập tin qua Spotlight (`NSMetadataQuery`), nối thêm vào danh sách
///   mà không chặn kết quả Pha 1.
@MainActor @Observable
final class QuickSearchEngine {
    static let shared = QuickSearchEngine()

    private(set) var results: [QuickSearchResult] = []
    private(set) var isSearching = false

    private var fileSearchTask: Task<Void, Never>?
    private var activeQuery = ""
    private var frecency: [String: QuickSearchRankingRules.Record]

    private init() {
        let data = UserDefaults.standard.data(forKey: QuickSearchRankingRules.storageKey) ?? Data()
        self.frecency = QuickSearchRankingRules.decode(data)
    }

    func search(query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        fileSearchTask?.cancel()
        activeQuery = q

        guard !q.isEmpty else {
            results = []
            isSearching = false
            return
        }

        // Pha 1: Nguồn trong bộ nhớ chạy tức thì (0ms) — không đợi debounce hay Spotlight.
        let links = Quicklinks.shared.search(query: q)
        let snippets = TextSnippetStore.shared.quickSearchResults(query: q)
        let settingsPages = Self.searchSettingsPages(query: q)
        let appResults = AppLauncher.shared.search(query: q)
        let calc = Calculator.shared.evaluate(query: q).map { [$0] } ?? []

        let localCombined = calc + rankByFrecency(links + snippets + settingsPages + appResults)
        results = localCombined

        // Pha 2: Spotlight chỉ chạy từ 2 ký tự trở lên với debounce 120ms.
        guard q.count >= 2 else {
            isSearching = false
            return
        }

        isSearching = true
        fileSearchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }

            let fileResults = await FileSearch.shared.search(query: q)
            guard !Task.isCancelled, let self, self.activeQuery == q else { return }

            if !fileResults.isEmpty {
                self.results = localCombined + self.rankByFrecency(fileResults)
            }
            self.isSearching = false
        }
    }

    func recordExecution(of result: QuickSearchResult) {
        guard result.type != .calculator else { return }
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
        results = []
        isSearching = false
    }

    private func rankByFrecency(_ items: [QuickSearchResult]) -> [QuickSearchResult] {
        guard !items.isEmpty, !frecency.isEmpty else { return items }
        let now = Date().timeIntervalSince1970
        let order = QuickSearchRankingRules.sortIndices(
            items: items,
            keyOf: {
                QuickSearchRankingRules.itemKey(
                    typeRawValue: $0.type.rawValue,
                    title: $0.title,
                    subtitle: $0.subtitle
                )
            },
            records: frecency,
            now: now
        )
        return order.map { items[$0] }
    }

    private static func searchSettingsPages(query: String) -> [QuickSearchResult] {
        var matched: [QuickSearchResult] = []
        for dest in SidebarDestination.allCases {
            let texts = [dest.titleKey, L10n.english(dest.titleKey), dest.rawValue]
                + dest.searchAlsoKeys.flatMap { [$0, L10n.english($0)] }
                + SettingsSearchIndex.keywords(for: dest)
            guard SidebarSearch.matches(query: query, texts: texts) else { continue }
            let hint = SettingsSearchIndex.firstMatchedKeyword(for: dest, query: query)
            matched.append(QuickSearchResult(
                type: .settingsPage,
                title: dest.titleVI,
                subtitle: hint ?? L10n.t("Cài đặt XFinder"),
                icon: nil,
                action: {
                    Task { @MainActor in
                        AppState.shared.navigate(to: dest)
                    }
                }
            ))
            if matched.count >= 5 { break }
        }
        return matched
    }
}