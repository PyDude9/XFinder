import XCTest
import Foundation

/// Pure unit tests for Dynamic Island Home ("Tổng quan") snapshot rules:
/// module gating, empty state, active-work priority, narrow/wide layout columns, and L10n keys.
final class NotchHomeRulesTests: XCTestCase {
    typealias R = NotchHomeRules
    typealias Catalog = NotchDestinationCatalog
    typealias Avail = NotchDestinationAvailability

    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    func testEmptyStateWhenNoModulesHaveActiveSnapshots() {
        let snap = R.build(
            R.Input(
                catalog: Catalog.defaultState,
                availability: Avail.builtInOnly,
                now: now,
                nowPlaying: nil,
                calendar: nil,
                activeWork: R.ActiveWorkInput()
            )
        )
        XCTAssertTrue(snap.isEmpty)
        XCTAssertTrue(snap.cards.isEmpty)
        XCTAssertEqual(snap.layoutColumns(isNarrow: false), 1)
        XCTAssertEqual(snap.layoutColumns(isNarrow: true), 1)
        XCTAssertFalse(snap.quickDestinations.isEmpty)
        XCTAssertTrue(snap.quickDestinations.count <= 4)
    }

    func testRespectsCatalogAndAvailabilityGatingForEveryModule() {
        let catalog = Catalog.defaultState
            .setting(.nowPlaying, enabled: false)
            .setting(.calendar, enabled: true)
            .setting(.timer, enabled: false)
            .setting(.agents, enabled: false)
            .setting(.files, enabled: true)

        var avail = Avail.builtInOnly
        avail.calendarReady = false // feature disabled at feature page

        let snap = R.build(
            R.Input(
                catalog: catalog,
                availability: avail,
                now: now,
                nowPlaying: R.NowPlayingInput(headline: "Track", subline: "Artist", isPlaying: true, appName: "Music"),
                calendar: R.CalendarInput(
                    isAuthorized: true,
                    title: "Standup",
                    start: now.addingTimeInterval(600),
                    end: now.addingTimeInterval(2400),
                    isAllDay: false,
                    hasMeetingLink: true,
                    todayCount: 1
                ),
                activeWork: R.ActiveWorkInput(
                    clockLabel: "12:00",
                    clockMode: .pomodoro,
                    clockSymbol: "flame.fill",
                    clockPaused: false,
                    agentCount: 2,
                    agentsNeedingYou: 1,
                    agentBusy: true,
                    stagedFileCount: 3,
                    hasActiveFileTask: false
                )
            )
        )

        // Only `.files` is both enabled and ready; hidden/disabled Now Playing, Calendar, Timer, Agents are omitted.
        XCTAssertEqual(snap.cards.count, 1)
        XCTAssertEqual(snap.cards[0].kind, .activeWork)
        XCTAssertEqual(snap.cards[0].destination, .page(.files))
        XCTAssertEqual(snap.cards[0].extraActiveCount, 0)
        XCTAssertFalse(snap.quickDestinations.contains(.nowPlaying))
        XCTAssertFalse(snap.quickDestinations.contains(.calendar))
    }

    func testUnauthorizedCalendarNeverProducesCardWithoutPrompting() {
        let snap = R.build(
            R.Input(
                catalog: Catalog.defaultState,
                availability: Avail.builtInOnly,
                now: now,
                nowPlaying: nil,
                calendar: R.CalendarInput(
                    isAuthorized: false,
                    title: "Secret Event",
                    start: now.addingTimeInterval(300),
                    end: now.addingTimeInterval(1800),
                    isAllDay: false,
                    hasMeetingLink: false,
                    todayCount: 1
                ),
                activeWork: R.ActiveWorkInput()
            )
        )
        XCTAssertTrue(snap.isEmpty)
    }

    func testThreeCardWideLayoutAndOneColumnNarrowLayout() {
        let snap = R.build(
            R.Input(
                catalog: Catalog.defaultState,
                availability: Avail.builtInOnly,
                now: now,
                nowPlaying: R.NowPlayingInput(headline: "Lofi Beats", subline: "ChilledCow", isPlaying: true, appName: "Music"),
                calendar: R.CalendarInput(
                    isAuthorized: true,
                    title: "Design Sync",
                    start: now.addingTimeInterval(-300),
                    end: now.addingTimeInterval(1500),
                    isAllDay: false,
                    hasMeetingLink: true,
                    todayCount: 2
                ),
                activeWork: R.ActiveWorkInput(
                    clockLabel: "24:15",
                    clockMode: .pomodoro,
                    clockSymbol: "flame.fill",
                    clockPaused: false,
                    agentCount: 1,
                    agentsNeedingYou: 0,
                    agentBusy: true,
                    stagedFileCount: 2,
                    hasActiveFileTask: false
                )
            )
        )

        XCTAssertEqual(snap.cards.map(\.kind), [.nowPlaying, .calendar, .activeWork])
        XCTAssertEqual(snap.layoutColumns(isNarrow: false), 3)
        XCTAssertEqual(snap.layoutColumns(isNarrow: true), 1)
        // Running clock beats staged files and non-waiting busy agents; 2 other active subsystems counted.
        XCTAssertEqual(snap.cards[2].destination, .page(.timer))
        XCTAssertEqual(snap.cards[2].extraActiveCount, 2)
        // Meeting link surfaces meeting badge on calendar card.
        XCTAssertEqual(snap.cards[1].badge, .status(key: "Cuộc họp"))
    }

    func testWaitingAgentTakesPriorityOverRunningClock() {
        let snap = R.build(
            R.Input(
                catalog: Catalog.defaultState,
                availability: Avail.builtInOnly,
                now: now,
                nowPlaying: nil,
                calendar: nil,
                activeWork: R.ActiveWorkInput(
                    clockLabel: "05:00",
                    clockMode: .countdown,
                    clockSymbol: "timer",
                    clockPaused: false,
                    agentCount: 3,
                    agentsNeedingYou: 2,
                    agentBusy: true,
                    stagedFileCount: 0,
                    hasActiveFileTask: false
                )
            )
        )
        XCTAssertEqual(snap.cards.count, 1)
        XCTAssertEqual(snap.cards[0].destination, .page(.agents))
        XCTAssertEqual(snap.cards[0].badge, .countWaiting(2))
        XCTAssertEqual(snap.cards[0].extraActiveCount, 1)
    }

    func testAllHomeL10nKeysExistInStore() throws {
        let store = try L10nFixture.load()
        let requiredKeys = [
            "Tổng quan",
            "Đang phát",
            "Đang tạm dừng",
            "Đang diễn ra",
            "Cuộc họp",
            "Lịch sắp tới",
            "Tác vụ đang chạy",
            "Chưa có hoạt động nào từ các tab đang bật",
            "Bật nhạc, lịch hoặc bắt đầu tác vụ để xem nhanh tại đây.",
            "Mở nhanh",
            "Mở ",
            "Cài đặt",
            "Đang chạy",
            "Đang bận",
            "Đang xử lý tệp",
            " chờ phản hồi",
            " phiên",
            " tệp",
        ]
        for key in requiredKeys {
            guard let entry = store.entries[key] else {
                XCTFail("Missing L10n entry for Home key: \(key)")
                continue
            }
            XCTAssertFalse(entry.en.isEmpty, "Empty English translation for Home key: \(key)")
        }
    }

    // MARK: - Dynamic Notch Dashboard Card Rail & Edit Mode Rules

    func testDashboardDefaultLayoutCoversEveryCardAndEnablesCoreTen() {
        let state = NotchDashboardLayoutState.defaultState
        XCTAssertEqual(state.order.count, NotchDashboardCardID.allCases.count)
        XCTAssertEqual(Set(state.order).count, NotchDashboardCardID.allCases.count)
        XCTAssertEqual(state.visibleCards.count, 10)
        XCTAssertEqual(Set(state.visibleCards), NotchDashboardCardID.defaultEnabled)
    }

    func testDashboardToggleMoveAndPresetRoundTrip() {
        var state = NotchDashboardLayoutState.defaultState
        // Toggle off music, toggle on weather
        state = state.toggling(.music).toggling(.weather)
        XCTAssertFalse(state.enabled.contains(.music))
        XCTAssertTrue(state.enabled.contains(.weather))

        // Drag reorder & nudge visible
        let moved = state.moving(.weather, to: .timer)
        XCTAssertEqual(moved.order.firstIndex(of: .weather), state.order.firstIndex(of: .timer))
        let visBefore = moved.visibleCards
        let nudged = moved.movingVisible(visBefore[0], by: 1)
        XCTAssertEqual(nudged.visibleCards[1], visBefore[0])

        // Round-trip persistence + corrupt fallback
        let encoded = NotchDashboardLayoutState.encode(nudged)
        XCTAssertEqual(NotchDashboardLayoutState.decode(encoded), nudged.normalized())
        XCTAssertEqual(NotchDashboardLayoutState.decode(Data("corrupt".utf8)), .defaultState)

        // Presets switch sets cleanly
        let prog = state.applyingPreset(.programmer)
        XCTAssertEqual(prog.visibleCards, NotchDashboardPreset.programmer.enabledCards)
        let pers = state.applyingPreset(.personal)
        XCTAssertEqual(pers.visibleCards, NotchDashboardPreset.personal.enabledCards)
    }

    func testDashboardQuotesCycleDeterministically() {
        let total = NotchDashboardQuotes.catalog.count
        XCTAssertGreaterThanOrEqual(total, 8)
        XCTAssertEqual(NotchDashboardQuotes.nextIndex(after: total - 1), 0)
        XCTAssertEqual(NotchDashboardQuotes.quote(at: -1), NotchDashboardQuotes.quote(at: total - 1))
    }

    func testAllDashboardCardAndPresetL10nKeysExistInStore() throws {
        let store = try L10nFixture.load()
        for card in NotchDashboardCardID.allCases {
            let entry = store.entries[card.titleKey]
            XCTAssertNotNil(entry, "Missing L10n entry for Dashboard card: \(card.titleKey)")
            XCTAssertFalse((entry?.en ?? "").isEmpty)
        }
        for preset in NotchDashboardPreset.allCases {
            XCTAssertNotNil(store.entries[preset.titleKey], "Missing L10n entry for preset: \(preset.titleKey)")
            XCTAssertNotNil(store.entries[preset.subtitleKey], "Missing L10n entry for preset subtitle: \(preset.subtitleKey)")
        }
    }

    func testDevToolsJSONAndBase64Rules() throws {
        let pretty = try NotchDevToolsRules.formatJSON(#"{"b":1,"a":[2,3]}"#).get()
        XCTAssertTrue(pretty.contains("\n"))
        let minified = try NotchDevToolsRules.minifyJSON(pretty).get()
        XCTAssertEqual(minified, #"{"a":[2,3],"b":1}"#)
        XCTAssertEqual(NotchDevToolsRules.formatJSON("{bad"), .failure(.invalidJSON))

        let encoded = NotchDevToolsRules.encodeBase64("XFinder Notch 🚀")
        XCTAssertEqual(try NotchDevToolsRules.decodeBase64(encoded).get(), "XFinder Notch 🚀")
        XCTAssertEqual(NotchDevToolsRules.decodeBase64("%%%not-b64%%%"), .failure(.invalidBase64))
    }

    func testGitHubContributionsHTMLAndGraphQLParsing() throws {
        let html = """
        <h2>41 contributions in the last year</h2>
        <table>
          <td data-date="2026-11-01" data-level="0"></td>
          <td data-date="2026-11-02" data-level="2"></td>
          <td data-date="2026-11-03" data-level="4"></td>
        </table>
        """
        let snap = try XCTUnwrap(NotchGitHubRules.parseContributionsHTML(html, username: "torvalds"))
        XCTAssertEqual(snap.username, "torvalds")
        XCTAssertEqual(snap.totalContributions, 41)
        XCTAssertEqual(snap.weeks.first?.count, 3)
        XCTAssertEqual(snap.weeks.first?[2].level, 4)

        let gql = Data("""
        {"data":{"user":{"avatarUrl":"https://avatars.githubusercontent.com/u/1","contributionsCollection":{"contributionCalendar":{"totalContributions":12,"weeks":[{"contributionDays":[{"date":"2026-11-01","contributionCount":3,"contributionLevel":"SECOND_QUARTILE"},{"date":"2026-11-02","contributionCount":9,"contributionLevel":"FOURTH_QUARTILE"}]}]}}}}}
        """.utf8)
        let gqlSnap = try XCTUnwrap(NotchGitHubRules.parseGraphQLContributions(gql, username: "torvalds"))
        XCTAssertEqual(gqlSnap.totalContributions, 12)
        XCTAssertEqual(gqlSnap.weeks.first?.map(\.level), [2, 4])
    }

    func testTimerThemeAndAutoStartConfigRules() {
        XCTAssertEqual(NotchTimerTheme.allCases.count, 7)
        XCTAssertEqual(NotchTimerTheme.parse("focusTerminal"), .focusTerminal)
        XCTAssertEqual(NotchTimerTheme.parse("unknown"), .clean)

        let now = Date(timeIntervalSince1970: 10_000)
        let cfg = NotchPomodoro.Config(focusMinutes: 25, shortBreakMinutes: 5, longBreakMinutes: 15, autoStartBreaks: true, autoStartNextFocus: false)
        let pomo = NotchPomodoro(config: cfg).started(at: now)
        let afterFocus = pomo.advancedAfterCompletion(autoStartAt: now.addingTimeInterval(25 * 60))
        XCTAssertEqual(afterFocus.completed, .focus)
        XCTAssertEqual(afterFocus.state.phase, .shortBreak)
        XCTAssertTrue(afterFocus.state.isRunning, "autoStartBreaks=true starts the break automatically")

        let afterBreak = afterFocus.state.advancedAfterCompletion(autoStartAt: now.addingTimeInterval(30 * 60))
        XCTAssertEqual(afterBreak.completed, .shortBreak)
        XCTAssertEqual(afterBreak.state.phase, .focus)
        XCTAssertFalse(afterBreak.state.isRunning, "autoStartNextFocus=false keeps focus ready/idle")
    }
}
