import Foundation

/// Pure frecency ranking rules for the global Command Palette (`QuickSearchEngine`).
/// Stores bounded usage records (count + last-used timestamp) with exponential half-life decay
/// so frequently and recently launched items surface first without unbounded storage growth.
enum QuickSearchRankingRules {
    static let storageKey = "quickSearch.frecency"
    static let maxEntries = 256
    static let halfLifeSeconds: TimeInterval = 7 * 24 * 60 * 60 // 7 days

    struct Record: Codable, Equatable, Sendable {
        var count: Int
        var lastUsedAt: TimeInterval
    }

    /// Stable identifier for a quick search item across sessions.
    static func itemKey(typeRawValue: Int, title: String, subtitle: String) -> String {
        let anchor = subtitle.isEmpty ? title : subtitle
        return "\(typeRawValue):\(anchor)"
    }

    static func decode(_ data: Data) -> [String: Record] {
        guard !data.isEmpty,
              let raw = try? JSONDecoder().decode([String: Record].self, from: data)
        else { return [:] }
        return raw.filter { !$0.key.isEmpty && $0.value.count > 0 && $0.value.lastUsedAt.isFinite }
            .mapValues { Record(count: min($0.count, 1_000_000), lastUsedAt: $0.lastUsedAt) }
    }

    static func score(for record: Record, now: TimeInterval) -> Double {
        guard record.count > 0 else { return 0 }
        let age = max(0, now - record.lastUsedAt)
        let decay = pow(0.5, age / halfLifeSeconds)
        return Double(record.count) * decay
    }

    static func recording(key: String, in records: [String: Record], now: TimeInterval) -> [String: Record] {
        guard !key.isEmpty else { return records }
        var next = records
        let previous = next[key]
        let nextCount = min((previous?.count ?? 0) + 1, 1_000_000)
        next[key] = Record(count: nextCount, lastUsedAt: now)
        if next.count > maxEntries {
            let keep = next.sorted { lhs, rhs in
                let ls = score(for: lhs.value, now: now)
                let rs = score(for: rhs.value, now: now)
                if ls != rs { return ls > rs }
                if lhs.value.lastUsedAt != rhs.value.lastUsedAt {
                    return lhs.value.lastUsedAt > rhs.value.lastUsedAt
                }
                return lhs.key < rhs.key
            }.prefix(maxEntries)
            next = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        return next
    }

    static func encode(_ records: [String: Record]) -> Data {
        (try? JSONEncoder().encode(records)) ?? Data()
    }

    /// Promotes items with positive frecency ahead of unused items while preserving relative order on ties.
    static func sortIndices<T>(
        items: [T],
        keyOf: (T) -> String,
        records: [String: Record],
        now: TimeInterval
    ) -> [Int] {
        guard !items.isEmpty else { return [] }
        guard !records.isEmpty else { return Array(items.indices) }
        let scored: [(index: Int, score: Double, lastUsed: TimeInterval)] = items.enumerated().map { idx, item in
            if let rec = records[keyOf(item)] {
                return (idx, score(for: rec, now: now), rec.lastUsedAt)
            }
            return (idx, 0, -Double.infinity)
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.lastUsed != rhs.lastUsed { return lhs.lastUsed > rhs.lastUsed }
            return lhs.index < rhs.index
        }.map(\.index)
    }
}
