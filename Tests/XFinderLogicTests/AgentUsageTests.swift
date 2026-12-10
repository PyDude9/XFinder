import XCTest

/// §3b #37 — lines shaped exactly like the ones measured in ~/.claude/projects and ~/.codex/sessions (2026-10-13).
final class AgentUsageTests: XCTestCase {
    func testAntigravityQuotaAcceptsCurrentProviderFractionsAndRejectsExpiredWindows() throws {
        let now = try Date("2026-11-27T00:00:00Z", strategy: .iso8601)
        let data = Data("""
            {"quota":{
              "gemini-5h":{"remaining_fraction":0.42,"reset_time":"2026-11-27T01:00:00.000Z"},
              "gemini-weekly":{"remaining_fraction":0.61,"reset_time":"2026-11-26T23:59:59Z"},
              "credits":{"remaining_amount":24,"reset_time":"2026-11-27T01:00:00Z"},
              "disabled":{"remaining_fraction":1,"disabled":true,"reset_time":"2026-11-27T01:00:00Z"}
            }}
            """.utf8)
        let quota = AgentUsage.parseAntigravityQuota(data, capturedAt: now, now: now)
        XCTAssertEqual(quota.map(\.id), ["gemini-5h"])
        XCTAssertEqual(quota.first?.remaining, 0.42)
        XCTAssertEqual(quota.first?.usedPercent ?? 0, 58.0, accuracy: 0.01)
        XCTAssertTrue(AgentUsage.parseAntigravityQuota(data, capturedAt: now.addingTimeInterval(-901), now: now).isEmpty)

        // parseAntigravityQuotaRecords keeps expired buckets so UI can show "past its reset"
        let allRecords = AgentUsage.parseAntigravityQuotaRecords(data)
        XCTAssertEqual(allRecords.map(\.id), ["gemini-5h", "gemini-weekly"])

        // antigravityWindows prefers Gemini buckets for the primary 5h and 7d/weekly rings
        let windows = AgentUsage.antigravityWindows([
            AgentUsage.AntigravityQuota(id: "gemini-5h", remaining: 0.96, resetsAt: now.addingTimeInterval(3600)),
            AgentUsage.AntigravityQuota(id: "3p-5h", remaining: 1.0, resetsAt: now.addingTimeInterval(3600)),
            AgentUsage.AntigravityQuota(id: "gemini-weekly", remaining: 0.97, resetsAt: now.addingTimeInterval(86_400)),
            AgentUsage.AntigravityQuota(id: "3p-weekly", remaining: 0.0, resetsAt: now.addingTimeInterval(86_400)),
        ])
        XCTAssertEqual(windows.fiveHour?.id, "gemini-5h")
        XCTAssertEqual(windows.fiveHour?.usedPercent ?? 0, 4.0, accuracy: 0.01)
        XCTAssertEqual(windows.sevenDay?.id, "gemini-weekly")
        XCTAssertEqual(windows.sevenDay?.usedPercent ?? 0, 3.0, accuracy: 0.01)

        // isAntigravityStatusLineInstalled detects our statusLine script in settings.json
        let settingsInstalled = Data(#"{"statusLine":{"type":"command","command":"/usr/bin/osascript -l JavaScript '/Users/x/Library/Application Support/XFinder/AI Usage/xfinder-antigravity-statusline.js'"}}"#.utf8)
        let settingsEmpty = Data(#"{"model":"Gemini 4"}"#.utf8)
        XCTAssertTrue(AgentUsage.isAntigravityStatusLineInstalled(settingsData: settingsInstalled))
        XCTAssertFalse(AgentUsage.isAntigravityStatusLineInstalled(settingsData: settingsEmpty))
    }

    func testGeminiSessionCountsOnlyRecordedModelTokens() throws {
        let fixture = Data(#"{"sessionId":"abc","messages":[{"id":"a","type":"gemini","timestamp":"2026-11-27T00:00:00Z","tokens":{"input":120,"cached":20,"output":8}},{"id":"b","type":"user","timestamp":"2026-11-27T00:00:00Z","tokens":{"input":200,"output":10}}]}"#.utf8)
        let lines = AgentUsage.parseGeminiSession(fixture)
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(line.input, 100)
        XCTAssertEqual(AgentUsage.totals(lines + lines, since: .distantPast).output, 8)
    }

    func testAntigravityCountsFinalPlannerStepsAndDeduplicatesMirroredLogs() throws {
        let fixture = #"{"type":"PLANNER_RESPONSE","status":"DONE","step_index":17,"created_at":"2026-11-27T00:00:00Z","input_tokens":420,"output_tokens":30,"cache_read_tokens":1200}"#
        let line = try XCTUnwrap(AgentUsage.parseAntigravityStep(Data(fixture.utf8), conversation: "abc"))
        let totals = AgentUsage.totals([line, line], since: .distantPast)
        XCTAssertEqual(totals.messages, 1)
        XCTAssertEqual(totals.input, 420)
        XCTAssertEqual(totals.output, 30)
        let checkpoint = fixture.replacingOccurrences(of: "PLANNER_RESPONSE", with: "CHECKPOINT")
        XCTAssertNil(AgentUsage.parseAntigravityStep(Data(checkpoint.utf8), conversation: "abc"))
    }
    typealias U = AgentUsage

    func claude(_ id: String, req: String = "r1", ts: String, out: Int, input: Int = 2, cr: Int = 100, cc: Int = 50) -> String {
        """
        {"type":"assistant","requestId":"\(req)","timestamp":"\(ts)","message":{"id":"\(id)","model":"claude","usage":{"input_tokens":\(input),"cache_creation_input_tokens":\(cc),"cache_read_input_tokens":\(cr),"output_tokens":\(out),"service_tier":"standard"}}}
        """
    }

    func testRepeatedLinesOfOneMessageCountOnce() throws {
        // The measured shape: one message written once per content block, the streamed output growing.
        let lines = [claude("m1", ts: "2026-10-13T09:00:00.000Z", out: 10),
                     claude("m1", ts: "2026-10-13T09:00:01.000Z", out: 969),
                     claude("m1", ts: "2026-10-13T09:00:01.500Z", out: 969),
                     claude("m2", ts: "2026-10-13T09:30:00Z", out: 100)].compactMap(U.parseClaudeLine)
        XCTAssertEqual(lines.count, 4)
        let t = U.totals(lines, since: .distantPast)
        XCTAssertEqual(t.messages, 2, "5 882 lines were 2 256 messages here — never sum lines")
        XCTAssertEqual(t.output, 969 + 100, "the streamed message's LAST (largest) count")
        XCTAssertEqual(t.input, (2 + 50) * 2, "fresh input = prompt + cache writes; cache reads are not counted")
    }

    func testWindowCutsByTime() throws {
        let lines = [claude("old", ts: "2026-10-13T01:00:00Z", out: 500), claude("new", ts: "2026-10-13T08:00:00Z", out: 7)]
            .compactMap(U.parseClaudeLine)
        let since = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-13T05:00:00Z"))
        XCTAssertEqual(U.totals(lines, since: since).output, 7)
    }

    func testNonAssistantAndBrokenLinesAreIgnored() {
        XCTAssertNil(U.parseClaudeLine(#"{"type":"user","timestamp":"2026-10-13T09:00:00Z","message":{"id":"x","usage":{"output_tokens":5}}}"#))
        XCTAssertNil(U.parseClaudeLine(#"{"type":"assistant","message":{"id":"x","usage":{"output_tokens":5}}}"#), "no timestamp")
        XCTAssertNil(U.parseClaudeLine("not json \"usage\" \"assistant\""))
    }

    func codex(ts: String, primary: String, secondary: String = "null") -> String {
        """
        {"timestamp":"\(ts)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":\(primary),"secondary":\(secondary),"credits":{"has_credits":false},"plan_type":"plus"}}}
        """
    }

    func testCodexReadsItsOwnWindowsAndSkipsNullOnes() throws {
        let p = #"{"used_percent":10.0,"window_minutes":300,"resets_at":1789660056}"#
        let s = #"{"used_percent":25.0,"window_minutes":10080,"resets_at":1790071253}"#
        XCTAssertNil(U.parseCodexLine(codex(ts: "2026-09-23T09:33:58.389Z", primary: "null")), "most events carry primary: null")
        let a = try XCTUnwrap(U.parseCodexLine(codex(ts: "2026-09-17T10:55:31.546Z", primary: p, secondary: s)))
        XCTAssertEqual(a.primary?.usedPercent, 10)
        XCTAssertEqual(a.primary?.windowMinutes, 300)
        XCTAssertEqual(a.secondary?.windowMinutes, 10080)
        XCTAssertEqual(a.plan, "plus")
        let b = try XCTUnwrap(U.parseCodexLine(codex(ts: "2026-09-18T10:00:00Z", primary: #"{"used_percent":40,"window_minutes":300,"resets_at":1789700000}"#)))
        XCTAssertEqual(U.latest([b, a]), b, "the newest record wins whatever the order read")
    }

    func testAWindowPastItsResetIsNotCurrent() {
        let w = U.CodexWindow(usedPercent: 90, windowMinutes: 300, resetsAt: Date(timeIntervalSince1970: 1_000))
        XCTAssertFalse(U.isCurrent(w, now: Date(timeIntervalSince1970: 2_000)), "after the reset the old 90 % says nothing")
        XCTAssertTrue(U.isCurrent(w, now: Date(timeIntervalSince1970: 500)))
    }

    func testCompactNumbers() {
        XCTAssertEqual(U.compact(1_536_991, decimalComma: false), "1.5M")
        XCTAssertEqual(U.compact(1_536_991, decimalComma: true), "1,5M")
        XCTAssertEqual(U.compact(3_000, decimalComma: false), "3K")
        XCTAssertEqual(U.compact(812, decimalComma: false), "812")
        XCTAssertEqual(U.compact(651_799_843, decimalComma: false), "651.8M")
    }

    // MARK: Codex token totals — shaped exactly like `payload.info.total_token_usage` (measured 2026-10-13)

    func codexTokenCount(ts: String, input: Int, cached: Int, cacheWrite: Int = 0, output: Int, reasoning: Int = 0) -> String {
        let total = input + output
        return """
        {"timestamp":"\(ts)","ordinal":1,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"cache_write_input_tokens":\(cacheWrite),"output_tokens":\(output),"reasoning_output_tokens":\(reasoning),"total_tokens":\(total)},"last_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"cache_write_input_tokens":\(cacheWrite),"output_tokens":\(output),"reasoning_output_tokens":\(reasoning),"total_tokens":\(total)},"model_context_window":380000},"rate_limits":{"limit_id":"codex","limit_name":null,"primary":null,"secondary":null,"credits":null,"individual_limit":null,"spend_control_reached":null,"plan_type":null,"rate_limit_reached_type":null}}}
        """
    }

    func testParseCodexTokensReadsTheMeasuredShape() throws {
        // Measured 2026-10-13: cached_input_tokens is a SUBSET of input_tokens, not additional — fresh input is the
        // difference, matching Claude's "prompt + cache writes, cache reads not counted" sense.
        let line = codexTokenCount(ts: "2026-09-23T09:33:09.422Z", input: 19035, cached: 3968, output: 132)
        let p = try XCTUnwrap(U.parseCodexTokens(line))
        XCTAssertEqual(p.input, 19035 - 3968)
        XCTAssertEqual(p.output, 132)
        let expectedTime = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-23T09:33:09Z"))
        XCTAssertEqual(p.time.timeIntervalSince1970, expectedTime.timeIntervalSince1970, accuracy: 1)
    }

    func testParseCodexTokensIgnoresNonTokenCountLines() {
        XCTAssertNil(U.parseCodexTokens(#"{"timestamp":"2026-09-23T09:33:09Z","payload":{"type":"task_started"}}"#))
        XCTAssertNil(U.parseCodexTokens("not json at all"))
        XCTAssertNil(U.parseCodexTokens(#"{"payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1}}}}"#), "no timestamp")
    }

    func testCodexWindowTotalsIsImmuneToRepeatedEvents() throws {
        // Exact duplicate consecutive events were measured on this Mac (2 of 137). The cumulative-difference
        // approach reads the same "last point at/after since" both times, so a repeat changes nothing.
        let session = [
            codexTokenCount(ts: "2026-10-13T08:00:00Z", input: 1000, cached: 0, output: 100),
            codexTokenCount(ts: "2026-10-13T09:00:00Z", input: 2000, cached: 500, output: 300),
            codexTokenCount(ts: "2026-10-13T09:00:00Z", input: 2000, cached: 500, output: 300), // exact repeat
        ].compactMap(U.parseCodexTokens)
        XCTAssertEqual(session.count, 3)
        let since = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-13T08:30:00Z"))
        let t = U.codexWindowTotals([session], since: since)
        // baseline = the point before `since` (input 1000), last-at-or-after = the later point (input 1500 fresh)
        XCTAssertEqual(t.input, (2000 - 500) - 1000)
        XCTAssertEqual(t.output, 300 - 100)
        XCTAssertEqual(t.messages, 2, "both points at/after `since`, repeat included — messages counts points, not de-duplicated")
    }

    func testCodexWindowTotalsSubtractsBaselineWhenSessionStartedBeforeTheWindow() throws {
        let session = [
            codexTokenCount(ts: "2026-10-13T06:00:00Z", input: 500, cached: 0, output: 50), // before the window
            codexTokenCount(ts: "2026-10-13T08:00:00Z", input: 900, cached: 100, output: 120),
        ].compactMap(U.parseCodexTokens)
        let since = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-13T07:00:00Z"))
        let t = U.codexWindowTotals([session], since: since)
        XCTAssertEqual(t.input, (900 - 100) - 500, "only the usage SINCE the window start, not the whole session")
        XCTAssertEqual(t.output, 120 - 50)
        XCTAssertEqual(t.messages, 1)
    }

    func testCodexWindowTotalsIsZeroForASessionEntirelyBeforeTheWindow() throws {
        let session = [
            codexTokenCount(ts: "2026-10-13T01:00:00Z", input: 500, cached: 0, output: 50),
            codexTokenCount(ts: "2026-10-13T02:00:00Z", input: 900, cached: 100, output: 120),
        ].compactMap(U.parseCodexTokens)
        let since = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-13T08:00:00Z"))
        let t = U.codexWindowTotals([session], since: since)
        XCTAssertEqual(t.input, 0)
        XCTAssertEqual(t.output, 0)
        XCTAssertEqual(t.messages, 0, "no points at/after `since`, so this session contributes nothing")
    }

    func testCodexWindowTotalsSumsAcrossSessions() throws {
        let since = Date(timeIntervalSince1970: 1_000_000)
        let sessionA = [AgentUsage.CodexTokenPoint(time: since.addingTimeInterval(-100), input: 10, output: 5),
                        AgentUsage.CodexTokenPoint(time: since.addingTimeInterval(100), input: 60, output: 25)]
        let sessionB = [AgentUsage.CodexTokenPoint(time: since.addingTimeInterval(50), input: 200, output: 40)]
        let t = U.codexWindowTotals([sessionA, sessionB], since: since)
        XCTAssertEqual(t.input, (60 - 10) + 200, "session B has no point before `since`, so its baseline is 0")
        XCTAssertEqual(t.output, (25 - 5) + 40)
        XCTAssertEqual(t.messages, 2, "one point at/after `since` per session")
    }

    // MARK: Reading only what was appended (2026-10-21)

    func testLinesAreSplitAcrossChunksAndTheUnfinishedEndWaits() {
        var tail = AgentUsage.LogTail()
        XCTAssertEqual(AgentUsage.lines(in: Data("a\nbb\ncc".utf8), tail: &tail).map { String(decoding: $0, as: UTF8.self) }, ["a", "bb"])
        XCTAssertEqual(tail.pending, Data("cc".utf8), "the line still being written waits for its newline")
        XCTAssertEqual(AgentUsage.lines(in: Data("c\n\nd".utf8), tail: &tail).map { String(decoding: $0, as: UTF8.self) }, ["ccc"])
        XCTAssertEqual(tail.offset, 11, "offset counts every byte read, so the next scan seeks past them")
        XCTAssertEqual(tail.pending, Data("d".utf8))
    }

    func testAShrunkFileIsReadAgainFromTheStart() {
        let tail = AgentUsage.LogTail(offset: 500, pending: Data())
        XCTAssertTrue(AgentUsage.mustRestart(tail, fileSize: 100))
        XCTAssertFalse(AgentUsage.mustRestart(tail, fileSize: 500))
        XCTAssertFalse(AgentUsage.mustRestart(tail, fileSize: 900))
    }

    func testTheMarkerIsFoundInBytes() {
        XCTAssertTrue(AgentUsage.contains(Data("{\"usage\":{}}".utf8), "\"usage\""))
        XCTAssertFalse(AgentUsage.contains(Data("{\"type\":\"user\"}".utf8), "\"usage\""))
    }

    // MARK: Hook event logs are kept 7 days (2026-10-23)

    func testOnlyEventDayFilesOlderThanAWeekExpire() {
        let now = ISO8601DateFormatter().date(from: "2026-10-23T12:00:00Z")!
        let names = ["events-2026-10-14.jsonl", "events-2026-10-15.jsonl", "events-2026-10-16.jsonl", "events-2026-10-23.jsonl",
                     "events-2026-10-01.json", "events-2026-10-011.jsonl", "notes.jsonl", "events-latest.jsonl", "events-2026-10-1x.jsonl"]
        XCTAssertEqual(AgentEvents.expiredEventFiles(names, now: now), ["events-2026-10-14.jsonl", "events-2026-10-15.jsonl"],
                       "the 16th is exactly 7 days old and stays; anything not shaped like a day file is never touched")
        XCTAssertEqual(AgentEvents.keepDays, 7)
    }

    // MARK: Antigravity Pulse — Proto3 zero-omission, pool normalization, model quotas & burn-rate forecast

    func testAntigravityPulseHandlesProto3OmittedZeroWithFutureResetTime() throws {
        let now = try Date("2026-12-03T05:00:00Z", strategy: .iso8601)
        let exhausted = try XCTUnwrap(AgentUsage.normalizePulseQuotaFraction(["resetTime": "2026-12-03T09:00:00Z"], now: now))
        XCTAssertEqual(exhausted.remainingPct, 0, accuracy: 0.01)
        XCTAssertEqual(exhausted.usedPct, 100, accuracy: 0.01)
        XCTAssertEqual(exhausted.resetInSec, 4 * 3600)
        XCTAssertNil(AgentUsage.normalizePulseQuotaFraction([:], now: now))
    }

    func testAntigravityPulseBuildsPoolsModelsAndMasksEmail() throws {
        let now = try Date("2026-12-03T05:00:00Z", strategy: .iso8601)
        let userStatusJSON = Data("""
        {
          "userStatus": {
            "email": "developer@example.com",
            "name": "Alex",
            "userTier": { "id": "g1-pro-tier", "name": "Google AI Pro" },
            "cascadeModelConfigData": {
              "clientModelConfigs": [
                {
                  "label": "Gemini 4 Hydrogen (High)",
                  "modelId": "gemini-4-hydrogen-high",
                  "modelOrAlias": { "model": "MODEL_PLACEHOLDER_M525" },
                  "quotaInfo": { "remainingFraction": 0.9, "resetTime": "2026-12-03T09:00:00Z" }
                },
                {
                  "label": "Gemini 4 Carbon",
                  "modelId": "gemini-4-carbon-disabled",
                  "modelOrAlias": { "model": "MODEL_PLACEHOLDER_M670" },
                  "quotaInfo": {}
                }
              ]
            }
          }
        }
        """.utf8)
        let quotaSummaryJSON = Data("""
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                { "bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.9, "resetTime": "2026-12-03T09:00:00Z" },
                { "bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.85, "resetTime": "2026-12-08T05:00:00Z" }
              ]
            },
            {
              "displayName": "Claude & GPT",
              "buckets": [
                { "bucketId": "claude-5h", "window": "5h", "remainingFraction": 0.5, "resetTime": "2026-12-03T07:00:00Z" }
              ]
            }
          ]
        }
        """.utf8)

        let report = try XCTUnwrap(AgentUsage.buildAntigravityPulseReport(
            userStatusData: userStatusJSON,
            quotaSummaryData: quotaSummaryJSON,
            source: "desktop_daemon",
            now: now
        ))
        XCTAssertTrue(report.connected)
        XCTAssertEqual(report.emailMasked, "de****@example.com")
        XCTAssertEqual(report.tierName, "Google AI Pro")
        XCTAssertEqual(report.pools.count, 2)
        let gemini = try XCTUnwrap(report.pools.first { $0.poolKey == "Gemini" })
        XCTAssertEqual(gemini.bucket5h?.remainingPct ?? -1, 90, accuracy: 0.1)
        XCTAssertEqual(gemini.bucketWeekly?.remainingPct ?? -1, 85, accuracy: 0.1)
        XCTAssertEqual(gemini.tightestRemainingPct, 85, accuracy: 0.1)
        XCTAssertEqual(gemini.models, ["Gemini 4 Hydrogen (High)"])
        XCTAssertEqual(report.modelQuotas.count, 2)
        XCTAssertTrue(report.modelQuotas[0].available)
        XCTAssertFalse(report.modelQuotas[1].available)

        let legacy = AgentUsage.legacyAntigravityBuckets(from: report, now: now)
        XCTAssertEqual(legacy.count, 3)
    }

    func testAntigravityPulseHubCandidateAndBurnForecast() throws {
        let now = try Date("2026-12-03T05:00:00Z", strategy: .iso8601)
        let hubData = Data(#"{"pid":1234,"csrfToken":"tok_abc","httpPort":41000,"httpsPort":41001}"#.utf8)
        let cand = try XCTUnwrap(AgentUsage.parseHubCandidate(hubData, mtime: now, source: "desktop_daemon"))
        XCTAssertEqual(cand.pid, 1234)
        XCTAssertEqual(cand.urls.count, 2)
        XCTAssertTrue(cand.urls.allSatisfy(AgentUsage.isLoopbackURL))
        XCTAssertFalse(AgentUsage.isLoopbackURL(URL(string: "https://example.com")!))

        let bucket = try XCTUnwrap(AgentUsage.normalizePulseQuotaFraction(
            ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.40, "resetTime": "2026-12-03T09:00:00Z"],
            now: now
        ))
        let samples = [
            AgentUsage.AntigravityQuotaSample(timestamp: now.addingTimeInterval(-1800), remainingPct: 60, resetAt: bucket.resetsAt),
            AgentUsage.AntigravityQuotaSample(timestamp: now, remainingPct: 40, resetAt: bucket.resetsAt),
        ]
        let fc = AgentUsage.computeBurnForecast(samples: samples, bucket: bucket, now: now)
        XCTAssertEqual(fc.status, "at_risk")
        XCTAssertTrue(fc.willExhaustBeforeReset)
        XCTAssertGreaterThan(fc.burnRatePctPerHour, 30)
    }
}
