import Foundation

/// XF-T42 W2 — Pure LRU tick and byte-budget eviction rules for `FileIconCache`.
/// Foundation-only; symlinked into `Tests/XFinderLogicTests`.
enum IconCacheRules {
    /// Default memory ceiling for rendered QuickLook thumbnails (96 MiB).
    static let defaultBudgetBytes: Int = 96 * 1_024 * 1_024
    /// Floor per cached thumbnail so tiny/vector representations still carry metadata overhead.
    static let minimumEntryBytes: Int = 4_096

    /// Decoded RGBA byte cost of a thumbnail (`max(4096, pixelWidth * pixelHeight * 4)`), overflow-safe.
    static func byteCost(pixelWidth: Int, pixelHeight: Int) -> Int {
        guard pixelWidth > 0, pixelHeight > 0 else { return minimumEntryBytes }
        let (pixels, overflowPixels) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        if overflowPixels { return Int.max }
        let (rgbaBytes, overflowBytes) = pixels.multipliedReportingOverflow(by: 4)
        if overflowBytes { return Int.max }
        return max(minimumEntryBytes, rgbaBytes)
    }

    /// 90 % watermark of `budgetBytes` (`budgetBytes * 9 / 10` without intermediate overflow).
    static func targetBytesAfterEviction(budgetBytes: Int) -> Int {
        guard budgetBytes > 0 else { return 0 }
        let quotient: Int = budgetBytes / 10
        let remainder: Int = budgetBytes % 10
        return quotient * 9 + (remainder * 9) / 10
    }

    /// Selects the stalest keys (lowest monotonic `tick` first) when `totalBytes > budgetBytes`, stopping once the
    /// remaining bytes drop to `<= 90%` of `budgetBytes` so callers evict in amortized batches rather than every insert.
    static func evictionVictims<Key>(
        items: [(key: Key, tick: UInt64, bytes: Int)],
        totalBytes: Int,
        budgetBytes: Int
    ) -> [Key] {
        guard totalBytes > budgetBytes, !items.isEmpty else { return [] }
        let target: Int = targetBytesAfterEviction(budgetBytes: budgetBytes)
        let indexed = items.enumerated().sorted { lhs, rhs in
            if lhs.element.tick != rhs.element.tick {
                return lhs.element.tick < rhs.element.tick
            }
            return lhs.offset < rhs.offset
        }
        var remaining: Int = totalBytes
        var victims: [Key] = []
        victims.reserveCapacity(min(items.count, 32))
        for (_, entry) in indexed {
            if remaining <= target && budgetBytes > 0 { break }
            victims.append(entry.key)
            let freed: Int = max(0, entry.bytes)
            let (next, underflow) = remaining.subtractingReportingOverflow(freed)
            remaining = underflow ? Int.min : next
            if budgetBytes <= 0 && remaining <= 0 && victims.count == items.count {
                break
            }
        }
        return victims
    }

    /// Deterministic overload breaking equal-`tick` ties by `Comparable` key.
    static func evictionVictims<Key: Comparable>(
        items: [(key: Key, tick: UInt64, bytes: Int)],
        totalBytes: Int,
        budgetBytes: Int
    ) -> [Key] {
        guard totalBytes > budgetBytes, !items.isEmpty else { return [] }
        let target: Int = targetBytesAfterEviction(budgetBytes: budgetBytes)
        let sorted = items.sorted { lhs, rhs in
            if lhs.tick != rhs.tick { return lhs.tick < rhs.tick }
            return lhs.key < rhs.key
        }
        var remaining: Int = totalBytes
        var victims: [Key] = []
        victims.reserveCapacity(min(items.count, 32))
        for entry in sorted {
            if remaining <= target && budgetBytes > 0 { break }
            victims.append(entry.key)
            let freed: Int = max(0, entry.bytes)
            let (next, underflow) = remaining.subtractingReportingOverflow(freed)
            remaining = underflow ? Int.min : next
        }
        return victims
    }

    /// Selects the oldest `items.count - keepCount` keys by `tick` for count-based relief (`PressureRules.Plan`).
    static func countEvictionVictims<Key: Comparable>(
        items: [(key: Key, tick: UInt64)],
        keepCount: Int
    ) -> [Key] {
        let clampedKeep: Int = max(0, keepCount)
        guard items.count > clampedKeep else { return [] }
        let dropCount: Int = items.count - clampedKeep
        let sorted = items.sorted { lhs, rhs in
            if lhs.tick != rhs.tick { return lhs.tick < rhs.tick }
            return lhs.key < rhs.key
        }
        return sorted.prefix(dropCount).map(\.key)
    }
}
