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

    func testCompositeScorePrioritizesPrefixAndFrecencyAndRunning() {
        let now: TimeInterval = 1_700_000_000
        let prefixApp = QuickSearchRankingRules.compositeScore(
            matchScore: 910, typeBoost: 95, frecencyRecord: nil, isRunning: false, now: now
        )
        let weakSettings = QuickSearchRankingRules.compositeScore(
            matchScore: 680, typeBoost: 20, frecencyRecord: nil, isRunning: false, now: now
        )
        XCTAssertGreaterThan(prefixApp, weakSettings)

        let runningApp = QuickSearchRankingRules.compositeScore(
            matchScore: 800, typeBoost: 95, frecencyRecord: nil, isRunning: true, now: now
        )
        let idleApp = QuickSearchRankingRules.compositeScore(
            matchScore: 800, typeBoost: 95, frecencyRecord: nil, isRunning: false, now: now
        )
        XCTAssertGreaterThan(runningApp, idleApp)

        let frequentApp = QuickSearchRankingRules.compositeScore(
            matchScore: 790,
            typeBoost: 95,
            frecencyRecord: .init(count: 10, lastUsedAt: now - 30),
            isRunning: false,
            now: now
        )
        let unusedPrefixApp = QuickSearchRankingRules.compositeScore(
            matchScore: 910,
            typeBoost: 95,
            frecencyRecord: nil,
            isRunning: false,
            now: now
        )
        XCTAssertGreaterThan(frequentApp, unusedPrefixApp)
    }

    func testMatcherFoldsVietnameseAndExtractsInitials() {
        XCTAssertEqual(QuickSearchMatcher.fold("Cài đặt hệ thống"), "cai dat he thong")
        XCTAssertEqual(QuickSearchMatcher.fold("Đóng ứng dụng"), "dong ung dung")
        XCTAssertEqual(QuickSearchMatcher.fold("Máy tính"), "may tinh")
        XCTAssertEqual(QuickSearchMatcher.initials(of: "Visual Studio Code"), "vsc")
        XCTAssertEqual(QuickSearchMatcher.initials(of: "TinyCast"), "tc")
        XCTAssertEqual(QuickSearchMatcher.initials(of: "Activity Monitor"), "am")
    }

    func testMatcherRankingOrderAndNoiseRejection() {
        let exact = QuickSearchMatcher.matchScore(queryFolded: "safari", targetFolded: "safari", initialsFolded: "s")
        let prefix = QuickSearchMatcher.matchScore(queryFolded: "saf", targetFolded: "safari", initialsFolded: "s")
        let acronym = QuickSearchMatcher.matchScore(queryFolded: "vsc", targetFolded: "visual studio code", initialsFolded: "vsc")
        let wordBoundary = QuickSearchMatcher.matchScore(queryFolded: "code", targetFolded: "visual studio code", initialsFolded: "vsc")
        let substring = QuickSearchMatcher.matchScore(queryFolded: "tudi", targetFolded: "visual studio code", initialsFolded: "vsc")
        let tightFuzzy = QuickSearchMatcher.matchScore(queryFolded: "sfr", targetFolded: "safari", initialsFolded: "s")

        XCTAssertEqual(exact, 1000)
        XCTAssertNotNil(prefix)
        XCTAssertNotNil(acronym)
        XCTAssertNotNil(wordBoundary)
        XCTAssertNotNil(substring)
        XCTAssertNotNil(tightFuzzy)

        XCTAssertGreaterThan(exact!, prefix!)
        XCTAssertGreaterThan(prefix!, acronym!)
        XCTAssertGreaterThan(acronym!, wordBoundary!)
        XCTAssertGreaterThan(wordBoundary!, substring!)
        XCTAssertGreaterThan(substring!, tightFuzzy!)

        // Reject scattered coincidence across a long unrelated string
        let scattered = QuickSearchMatcher.matchScore(
            queryFolded: "xyz",
            targetFolded: "ax00000000y00000000z",
            initialsFolded: "a"
        )
        XCTAssertNil(scattered)

        // Primary match beats identical alternate match
        let primaryOnly = QuickSearchMatcher.bestScore(
            queryFolded: "notes",
            primaryFolded: "notes",
            primaryInitials: "n",
            alternatesFolded: ["ghi chu"]
        )
        let alternateOnly = QuickSearchMatcher.bestScore(
            queryFolded: "ghi chu",
            primaryFolded: "notes",
            primaryInitials: "n",
            alternatesFolded: ["ghi chu"]
        )
        XCTAssertNotNil(primaryOnly)
        XCTAssertNotNil(alternateOnly)
        XCTAssertGreaterThan(primaryOnly!, alternateOnly!)
    }

    func testScopeParsing() {
        XCTAssertEqual(QuickSearchScope.parse(""), .all(query: ""))
        XCTAssertEqual(QuickSearchScope.parse("safari"), .all(query: "safari"))
        XCTAssertEqual(QuickSearchScope.parse("> ls -la"), .shell(command: "ls -la"))
        XCTAssertEqual(QuickSearchScope.parse(">"), .shell(command: ""))
        XCTAssertEqual(QuickSearchScope.parse("clip hello"), .clipboard(query: "hello"))
        XCTAssertEqual(QuickSearchScope.parse("clip"), .clipboard(query: ""))
        XCTAssertEqual(QuickSearchScope.parse("c dark"), .commands(query: "dark"))
        XCTAssertEqual(QuickSearchScope.parse("cmd sleep"), .commands(query: "sleep"))
        XCTAssertEqual(QuickSearchScope.parse("app saf"), .apps(query: "saf"))
        XCTAssertEqual(QuickSearchScope.parse("f report"), .files(query: "report"))
        XCTAssertEqual(QuickSearchScope.parse("file notes"), .files(query: "notes"))
    }

    func testQuicklinkExpansionAndDirectURL() {
        XCTAssertEqual(
            QuickSearchQuicklinkRules.resolvedURL(template: "https://example.com/search?q={query}", argument: "swift 6")?.absoluteString,
            "https://example.com/search?q=swift%206"
        )
        XCTAssertEqual(
            QuickSearchQuicklinkRules.resolvedURL(template: "https://docs.rs/%s", argument: "tokio")?.absoluteString,
            "https://docs.rs/tokio"
        )
        XCTAssertEqual(
            QuickSearchQuicklinkRules.resolvedURL(template: "https://www.google.com", argument: "mac app")?.absoluteString,
            "https://www.google.com/search?q=mac%20app"
        )
        XCTAssertEqual(
            QuickSearchQuicklinkRules.resolvedURL(template: "https://github.com", argument: "xfinder")?.absoluteString,
            "https://github.com/search?q=xfinder"
        )
        XCTAssertEqual(
            QuickSearchQuicklinkRules.resolvedURL(template: "https://youtube.com", argument: "lofi")?.absoluteString,
            "https://www.youtube.com/results?search_query=lofi"
        )

        XCTAssertEqual(QuickSearchQuicklinkRules.directBrowserURL(for: "https://tinycast.dev")?.absoluteString, "https://tinycast.dev")
        XCTAssertEqual(QuickSearchQuicklinkRules.directBrowserURL(for: "github.com/apple")?.absoluteString, "https://github.com/apple")
        XCTAssertEqual(QuickSearchQuicklinkRules.directBrowserURL(for: "localhost:3000")?.absoluteString, "http://localhost:3000")
        XCTAssertNil(QuickSearchQuicklinkRules.directBrowserURL(for: "safari"))
        XCTAssertNil(QuickSearchQuicklinkRules.directBrowserURL(for: "hello world.com"))
    }

    func testOfflineCalcBasePercentageAndUnits() {
        XCTAssertEqual(QuickSearchCalcRules.evaluate("0xff")?.copyValue, "255")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("0b1010")?.copyValue, "10")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("255 to hex")?.copyValue, "0xFF")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("42 to bin")?.copyValue, "0b101010")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("64 in oct")?.copyValue, "0o100")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("0x10 -> dec")?.copyValue, "16")

        XCTAssertEqual(QuickSearchCalcRules.evaluate("15% of 240")?.copyValue, "36")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("200 + 15%")?.copyValue, "230")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("200 - 15%")?.copyValue, "170")

        XCTAssertEqual(QuickSearchCalcRules.evaluate("1000 m to km")?.copyValue, "1 km")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("2.5 gb to mb")?.copyValue, "2500 MB")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("1 gib to mib")?.copyValue, "1024 MiB")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("90 min to h")?.copyValue, "1.5 h")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("32 f to c")?.copyValue, "0 °C")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("100 c to f")?.copyValue, "212 °F")
        XCTAssertEqual(QuickSearchCalcRules.evaluate("10km to m")?.copyValue, "10000 m")

        // Incompatible dimensions must not convert
        XCTAssertNil(QuickSearchCalcRules.evaluate("10 kg to km"))
        XCTAssertNil(QuickSearchCalcRules.evaluate("safari"))
    }
}
