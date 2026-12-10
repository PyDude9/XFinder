import Foundation
import AppKit
import Observation

/// Liên kết nhanh (chuẩn TinyCast): từ khóa → URL (hỗ trợ tham số `{query}` / `%s`, ví dụ `gg swift 6`,
/// `gh xfinder`, `yt lofi`). CRUD thật, lưu trong UserDefaults (`quickSearch.quicklinks`).
@MainActor @Observable
final class Quicklinks {
    static let shared = Quicklinks()

    struct Quicklink: Codable, Identifiable, Equatable {
        var id = UUID()
        var keyword: String
        var title: String
        var url: String
    }

    private static let storageKey = "quickSearch.quicklinks"

    private static let defaults: [Quicklink] = [
        .init(keyword: "gg", title: "Google", url: "https://google.com"),
        .init(keyword: "gh", title: "GitHub", url: "https://github.com"),
        .init(keyword: "yt", title: "YouTube", url: "https://youtube.com"),
    ]

    private(set) var links: [Quicklink]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([Quicklink].self, from: data) {
            links = saved
        } else {
            links = Self.defaults
            persist()
        }
    }

    func add(keyword: String, title: String, url: String) {
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = Self.normalizeURL(url)
        guard !k.isEmpty, !t.isEmpty, !u.isEmpty else { return }
        links.append(Quicklink(keyword: k, title: t, url: u))
        persist()
    }

    func update(_ link: Quicklink, keyword: String, title: String, url: String) {
        guard let i = links.firstIndex(where: { $0.id == link.id }) else { return }
        var updated = links[i]
        updated.keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.url = Self.normalizeURL(url)
        links[i] = updated
        persist()
    }

    func delete(_ link: Quicklink) {
        links.removeAll { $0.id == link.id }
        persist()
    }

    /// Hỗ trợ cả khớp từ khoá thường (`gh`) lẫn cú pháp truyền tham số (`gg swift 6` / `gh xfinder`).
    func search(query: String) -> [QuickSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let qLower = trimmed.lowercased()
        guard !qLower.isEmpty else { return [] }

        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let headKeyword = parts.first.map { $0.lowercased() } ?? ""
        let argText = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : nil

        let scored = links.compactMap { link -> (Int, QuickSearchResult)? in
            let k = link.keyword.lowercased()
            let matchScore: Int
            let effectiveArg: String?

            if k == qLower {
                matchScore = 995
                effectiveArg = nil
            } else if k == headKeyword, let argText, !argText.isEmpty {
                matchScore = 990
                effectiveArg = argText
            } else if k.hasPrefix(qLower) {
                matchScore = 880
                effectiveArg = nil
            } else if let s = QuickSearchMatcher.matchScore(
                queryFolded: QuickSearchMatcher.fold(trimmed),
                targetFolded: QuickSearchMatcher.fold(link.title),
                initialsFolded: QuickSearchMatcher.initials(of: link.title)
            ) {
                matchScore = max(450, s - 40)
                effectiveArg = nil
            } else {
                return nil
            }

            guard let targetURL = QuickSearchQuicklinkRules.resolvedURL(template: link.url, argument: effectiveArg) else {
                return nil
            }
            let displayTitle = effectiveArg.map { "\(link.title): \($0)" } ?? link.title
            let subtitle = effectiveArg != nil ? targetURL.absoluteString : "\(link.keyword) → \(link.url)"

            let result = QuickSearchResult(
                type: .quicklink,
                title: displayTitle,
                subtitle: subtitle,
                icon: nil,
                symbolOverride: "link.circle.fill",
                matchScore: matchScore,
                primaryActionLabelKey: "Mở",
                copyValue: targetURL.absoluteString,
                action: {
                    NSWorkspace.shared.open(targetURL)
                }
            )
            return (matchScore, result)
        }

        return scored
            .sorted { $0.0 > $1.0 }
            .prefix(4)
            .map(\.1)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(links) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    private static func normalizeURL(_ raw: String) -> String {
        let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return u }
        if u.hasPrefix("http://") || u.hasPrefix("https://") { return u }
        return "https://" + u
    }
}
