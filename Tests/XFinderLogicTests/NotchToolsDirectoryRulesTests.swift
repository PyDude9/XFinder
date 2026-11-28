import XCTest

final class NotchToolsDirectoryRulesTests: XCTestCase {

    // MARK: - Invariant I-1: Exact 31-ID Partition

    func testGroupPartitionMatchesCanonicalOrderExactly() {
        let grouped = NotchToolsDirectoryRules.allGroupedIDs
        let canonical = NotchDestinationCatalog.canonicalOrder

        XCTAssertEqual(canonical.count, 31, "Baseline canonicalOrder must have 31 destinations")
        XCTAssertEqual(grouped.count, canonical.count, "Grouped IDs must have zero duplicates and zero drops")
        XCTAssertEqual(Set(grouped), Set(canonical), "Grouped IDs must be an exact bijection with canonicalOrder")
        XCTAssertFalse(grouped.contains(.fileBrowser), "fileBrowser must remain excluded from canonicalOrder and Tools")

        for id in canonical {
            XCTAssertNotNil(NotchToolsDirectoryRules.group(for: id), "Every canonical ID must belong to a group: \(id)")
        }
    }

    func testAllOpenableDestinationsAppearExactlyOnceInMainDirectory() {
        let snap = NotchToolsDirectoryRules.directorySnapshot(
            query: "",
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: [.files, .timer]
        )

        XCTAssertEqual(snap.filteredOpenable.count, 31)
        XCTAssertEqual(Set(snap.filteredOpenable), Set(NotchDestinationCatalog.canonicalOrder))
        XCTAssertEqual(snap.pinnedItems, [.files, .timer])
        XCTAssertTrue(snap.unreadyItems.isEmpty)
        XCTAssertFalse(snap.isAllHidden)
    }

    // MARK: - Pin Storage (`notch.pinnedTools.v1`) & Intentional Empty Sentinel

    func testParsePinnedDistinguishesUnsetFromIntentionalEmpty() {
        XCTAssertNil(NotchToolsDirectoryRules.parsePinned(nil))
        XCTAssertNil(NotchToolsDirectoryRules.parsePinned(""))
        XCTAssertNil(NotchToolsDirectoryRules.parsePinned("   "))

        XCTAssertEqual(NotchToolsDirectoryRules.parsePinned("v1:none"), [])
        XCTAssertEqual(NotchToolsDirectoryRules.parsePinned("v1:"), [])
    }

    func testResolvedPinnedRespectsIntentionalEmptyAndNeverOverwritesWithDefaults() {
        let resolvedEmpty = NotchToolsDirectoryRules.resolvedPinned(
            raw: NotchToolsDirectoryRules.pinnedEmptySentinel,
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady
        )
        XCTAssertEqual(resolvedEmpty, [])

        let resolvedDefault = NotchToolsDirectoryRules.resolvedPinned(
            raw: nil,
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady
        )
        XCTAssertEqual(resolvedDefault, [.files, .timer, .system, .aiUsage, .clipboard])
        XCTAssertFalse(resolvedDefault.contains(.home))
        XCTAssertFalse(resolvedDefault.contains(.fileBrowser))
    }

    func testSerializeAndParseRoundTripStripsDuplicatesHomeAndFileBrowser() {
        let serialized = NotchToolsDirectoryRules.serializePinned([
            .home, .timer, .files, .timer, .fileBrowser, .system
        ])
        XCTAssertEqual(serialized, "v1:timer,files,system")
        XCTAssertEqual(NotchToolsDirectoryRules.parsePinned(serialized), [.timer, .files, .system])

        XCTAssertEqual(NotchToolsDirectoryRules.serializePinned([]), "v1:none")
        XCTAssertEqual(NotchToolsDirectoryRules.serializePinned([.home, .fileBrowser]), "v1:none")

        // Unknown tokens dropped cleanly
        XCTAssertEqual(
            NotchToolsDirectoryRules.parsePinned("v1:unknownFoo,aiUsage,home,fileBrowser,notes,aiUsage"),
            [.aiUsage, .notes]
        )
    }

    func testDefaultPinnedTopsUpFromCatalogOrderWhenPreferredHidden() {
        var catalog = NotchDestinationCatalog.defaultState
        for id in NotchToolsDirectoryRules.preferredDefaultPins {
            catalog = catalog.setting(id, enabled: false)
        }
        let defaults = NotchToolsDirectoryRules.defaultPinned(
            catalog: catalog,
            availability: .builtInOnly
        )
        XCTAssertEqual(defaults.count, 5)
        XCTAssertFalse(defaults.contains(.home))
        for id in defaults {
            XCTAssertTrue(catalog.isOpenable(id, availability: .builtInOnly))
        }
    }

    func testTogglingPinAddsRemovesAndIgnoresHome() {
        let start: [NotchDestinationID] = [.files, .timer]
        XCTAssertEqual(NotchToolsDirectoryRules.togglingPin(.system, in: start), [.files, .timer, .system])
        XCTAssertEqual(NotchToolsDirectoryRules.togglingPin(.files, in: start), [.timer])
        XCTAssertEqual(NotchToolsDirectoryRules.togglingPin(.home, in: start), [.files, .timer])
        XCTAssertEqual(NotchToolsDirectoryRules.togglingPin(.fileBrowser, in: start), [.files, .timer])
    }

    // MARK: - Single-Row Toolbar Width Capping

    func testToolbarPlanCapsNarrowTo3AndWideTo5PreservingOverflow() {
        let pins: [NotchDestinationID] = [.files, .timer, .system, .aiUsage, .clipboard, .notes, .shortcuts]

        let narrow = NotchToolsDirectoryRules.toolbarPlan(
            isWide: false,
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: pins
        )
        XCTAssertTrue(narrow.showOverview)
        XCTAssertEqual(narrow.maxPinnedSlots, 3)
        XCTAssertEqual(narrow.pinnedSlots, [.files, .timer, .system])
        XCTAssertEqual(narrow.overflowPinned, [.aiUsage, .clipboard, .notes, .shortcuts])
        XCTAssertFalse(narrow.isAllHidden)

        let widePins: [NotchDestinationID] = [
            .files, .timer, .system, .aiUsage, .clipboard, .notes, .shortcuts, .weather, .stocks, .revenue, .calendar, .audio, .links
        ]
        let wide = NotchToolsDirectoryRules.toolbarPlan(
            isWide: true,
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: widePins
        )
        XCTAssertTrue(wide.showOverview)
        XCTAssertEqual(wide.maxPinnedSlots, 12)
        XCTAssertEqual(wide.pinnedSlots, [
            .files, .timer, .system, .aiUsage, .clipboard, .notes, .shortcuts, .weather, .stocks, .revenue, .calendar, .audio
        ])
        XCTAssertEqual(wide.overflowPinned, [.links])
        XCTAssertFalse(wide.isAllHidden)

        // Configurable wide limit clamping (4...20) and custom user cap
        XCTAssertEqual(NotchToolsDirectoryRules.clampedWidePinnedSlots(nil), 12)
        XCTAssertEqual(NotchToolsDirectoryRules.clampedWidePinnedSlots(1), 4)
        XCTAssertEqual(NotchToolsDirectoryRules.clampedWidePinnedSlots(16), 16)
        XCTAssertEqual(NotchToolsDirectoryRules.clampedWidePinnedSlots(99), 20)

        let custom = NotchToolsDirectoryRules.toolbarPlan(
            isWide: true,
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: widePins,
            wideLimit: 14
        )
        XCTAssertEqual(custom.maxPinnedSlots, 14)
        XCTAssertEqual(custom.pinnedSlots.count, 13)
        XCTAssertTrue(custom.overflowPinned.isEmpty)
    }

    func testToolbarPlanHidesOverviewWhenHomeDisabledAndHandlesAllHidden() {
        let noHome = NotchDestinationCatalog.defaultState.setting(.home, enabled: false)
        let plan = NotchToolsDirectoryRules.toolbarPlan(
            isWide: true,
            catalog: noHome,
            availability: .allReady,
            pinned: [.files, .timer]
        )
        XCTAssertFalse(plan.showOverview)
        XCTAssertEqual(plan.pinnedSlots, [.files, .timer])
        XCTAssertFalse(plan.isAllHidden)

        let allHidden = NotchToolsDirectoryRules.toolbarPlan(
            isWide: true,
            catalog: NotchDestinationCatalog.allHiddenState,
            availability: .allReady,
            pinned: [.files, .timer]
        )
        XCTAssertTrue(allHidden.isAllHidden)
        XCTAssertFalse(allHidden.showOverview)
        XCTAssertTrue(allHidden.pinnedSlots.isEmpty)
    }

    // MARK: - VI / EN / Diacritic-Insensitive / đ -> d / Shortcut Search

    func testSearchFoldsVietnameseDiacriticsAndBarredD() {
        XCTAssertEqual(NotchToolsDirectoryRules.normalizeSearchText("Đổi đơn vị"), "doi don vi")
        XCTAssertEqual(NotchToolsDirectoryRules.normalizeSearchText("Đang phát"), "dang phat")

        XCTAssertTrue(NotchToolsDirectoryRules.matches(.units, query: "doi don vi"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.units, query: "Đổi đơn vị"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.nowPlaying, query: "dang phat"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.timer, query: "dong ho"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.timer, query: "hen gio"))
    }

    func testSearchMatchesEnglishAliasesShortcutsAndDigits() {
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.shortcuts, query: "apple shortcuts"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.aiUsage, query: "quota"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.aiUsage, query: "gemini"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.files, query: "drop tray"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.timer, query: "T"))
        XCTAssertTrue(NotchToolsDirectoryRules.matches(.aiUsage, query: "7"))
        XCTAssertFalse(NotchToolsDirectoryRules.matches(.timer, query: "nonexistentxyz"))
    }

    func testSearchDeduplicatesPinnedItemsAndSearchesUnpinnedToo() {
        let snap = NotchToolsDirectoryRules.directorySnapshot(
            query: "shortcuts",
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: [.files, .shortcuts]
        )
        XCTAssertTrue(snap.isSearching)
        XCTAssertTrue(snap.pinnedItems.isEmpty, "Pinned section is hidden during search to avoid duplicates")
        XCTAssertEqual(snap.filteredOpenable, [.shortcuts])
        XCTAssertEqual(snap.navigableItems.count, 1)
    }

    // MARK: - Unready Separation & Stocks Exception

    func testUnreadySectionSeparatesDisabledFeatureAndUnconfiguredProviders() {
        let avail = NotchDestinationAvailability(
            nowPlayingReady: false,
            agentsReady: false,
            calendarReady: true,
            weatherConfigured: false,
            stocksConfigured: false,
            revenueConfigured: false
        )
        let catalog = NotchDestinationCatalog.defaultState.setting(.notes, enabled: false)
        let snap = NotchToolsDirectoryRules.directorySnapshot(
            query: "",
            catalog: catalog,
            availability: avail,
            pinned: [.files]
        )

        // Disabled tab (.notes) must NOT appear in either openable or unready
        XCTAssertFalse(snap.filteredOpenable.contains(.notes))
        XCTAssertFalse(snap.unreadyItems.map(\.id).contains(.notes))

        // Stocks exception: openable even when stocksConfigured == false
        XCTAssertTrue(snap.filteredOpenable.contains(.stocks))
        XCTAssertFalse(snap.unreadyItems.map(\.id).contains(.stocks))

        // Enabled-but-unready items appear in unreadyItems with accurate status & target
        let byID = Dictionary(uniqueKeysWithValues: snap.unreadyItems.map { ($0.id, $0) })
        XCTAssertEqual(byID[.nowPlaying]?.statusTitleKey, "Chưa bật")
        XCTAssertEqual(byID[.nowPlaying]?.settingsTarget, "media")
        XCTAssertEqual(byID[.agents]?.statusTitleKey, "Chưa bật")
        XCTAssertEqual(byID[.agents]?.settingsTarget, "aiAgents")
        XCTAssertEqual(byID[.aiUsage]?.statusTitleKey, "Chưa bật")
        XCTAssertEqual(byID[.aiUsage]?.settingsTarget, "aiAgents")
        XCTAssertEqual(byID[.weather]?.statusTitleKey, "Chưa kết nối")
        XCTAssertEqual(byID[.revenue]?.statusTitleKey, "Chưa kết nối")
        XCTAssertEqual(byID[.revenue]?.settingsTarget, "revenue")
    }

    // MARK: - Selection Clamping & Wrapping (Tab Disappearing Mid-Search)

    func testSelectionClampingAndMovement() {
        XCTAssertEqual(NotchToolsDirectoryRules.clampedSelectionIndex(5, count: 0), 0)
        XCTAssertEqual(NotchToolsDirectoryRules.clampedSelectionIndex(5, count: 3), 2)
        XCTAssertEqual(NotchToolsDirectoryRules.clampedSelectionIndex(-1, count: 3), 0)

        XCTAssertEqual(NotchToolsDirectoryRules.movedSelectionIndex(0, delta: -1, count: 4), 3)
        XCTAssertEqual(NotchToolsDirectoryRules.movedSelectionIndex(3, delta: 1, count: 4), 0)
        XCTAssertEqual(NotchToolsDirectoryRules.movedSelectionIndex(0, delta: 1, count: 0), 0)
    }

    func testMovingPinReordersPinnedBarAndClampsAtBounds() {
        let initial: [NotchDestinationID] = [.files, .timer, .system]
        XCTAssertEqual(NotchToolsDirectoryRules.movingPin(.timer, by: -1, in: initial), [.timer, .files, .system])
        XCTAssertEqual(NotchToolsDirectoryRules.movingPin(.timer, by: 1, in: initial), [.files, .system, .timer])
        XCTAssertEqual(NotchToolsDirectoryRules.movingPin(.files, by: -1, in: initial), initial)
        XCTAssertEqual(NotchToolsDirectoryRules.movingPin(.system, by: 1, in: initial), initial)

        // Drag-to-target reorder
        XCTAssertEqual(NotchToolsDirectoryRules.movingPin(.system, to: .files, in: initial), [.system, .files, .timer])
        XCTAssertEqual(NotchToolsDirectoryRules.movingPin(.files, to: .system, in: initial), [.timer, .system, .files])
    }

    func testToolsDirectoryExcludesDestinationsAlreadyVisibleOnNotchBar() {
        let pinned: [NotchDestinationID] = [.files, .timer, .system, .aiUsage, .clipboard]
        let onBar = NotchToolsDirectoryRules.barDestinations(
            isWide: true,
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: pinned,
            wideLimit: 4
        )
        // Overview + first 4 pinned slots are on the bar; 5th pinned (.clipboard) overflows so stays in Tools.
        XCTAssertEqual(onBar, [.home, .files, .timer, .system, .aiUsage])

        let snap = NotchToolsDirectoryRules.directorySnapshot(
            query: "",
            catalog: NotchDestinationCatalog.defaultState,
            availability: .allReady,
            pinned: pinned,
            excluding: onBar
        )
        XCTAssertTrue(snap.pinnedItems.isEmpty)
        XCTAssertFalse(snap.allOpenableOnBar)
        for id in onBar {
            XCTAssertFalse(snap.filteredOpenable.contains(id), "\(id) already on Notch bar must not appear in Tools")
        }
        XCTAssertTrue(snap.filteredOpenable.contains(.clipboard), "Overflow pinned tool not on bar must remain accessible in Tools")
        XCTAssertEqual(snap.filteredOpenable.count, 31 - onBar.count)
    }
}
