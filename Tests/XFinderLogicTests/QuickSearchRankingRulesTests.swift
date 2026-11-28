import XCTest
import Foundation

final class QuickSearchRankingRulesTests: XCTestCase {
    func testCorruptAndEmptyDataDecodeSafely() {
        XCTAssertTrue(QuickSearchRankingRules.decode(Data()).isEmpty)
        XCTAssertTrue(QuickSearchRankingRules.decode(Data("not-json".utf8)).isEmpty)
    }

    func testFrecencyPromotesRecentAndFrequentItems() {
        let now: TimeInterval = 1_700_000_000
        let twoWeeksAgo = now - (14 * 86_400)
        let records: [String: QuickSearchRankingRules.Record] = [
            "app:/Applications/Old.app": .init(count: 2, lastUsedAt: twoWeeksAgo),
            "app:/Applications/Recent.app": .init(count: 2, lastUsedAt: now - 60),
        ]
        let items = [
            "app:/Applications/Unused.app",
            "app:/Applications/Old.app",
            "app:/Applications/Recent.app",
        ]
        let order = QuickSearchRankingRules.sortIndices(
            items: items,
            keyOf: { $0 },
            records: records,
            now: now
        )
        XCTAssertEqual(order.map { items[$0] }, [
            "app:/Applications/Recent.app",
            "app:/Applications/Old.app",
            "app:/Applications/Unused.app",
        ])
    }

    func testRecordingEnforcesMaxEntriesBound() {
        let now: TimeInterval = 1_700_000_000
        var records: [String: QuickSearchRankingRules.Record] = [:]
        for i in 0..<(QuickSearchRankingRules.maxEntries + 30) {
            records = QuickSearchRankingRules.recording(
                key: "k\(i)",
                in: records,
                now: now + Double(i)
            )
        }
        XCTAssertEqual(records.count, QuickSearchRankingRules.maxEntries)
        XCTAssertNotNil(records["k\(QuickSearchRankingRules.maxEntries + 29)"])
    }

    func testRoundTripEncodeDecode() {
        let now: TimeInterval = 1_700_000_123
        let updated = QuickSearchRankingRules.recording(key: "3:/Applications/Safari.app", in: [:], now: now)
        let encoded = QuickSearchRankingRules.encode(updated)
        let decoded = QuickSearchRankingRules.decode(encoded)
        XCTAssertEqual(decoded, updated)
    }
}
