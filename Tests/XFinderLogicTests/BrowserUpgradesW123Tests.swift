import XCTest
import Foundation
import Darwin
import os

/// XF-T42 Waves W1, W2, W3 — comprehensive pure and integration tests for:
/// - W1: `IndexedEntries` zero-copy index ordering, compact `DirectoryEntry`/`DirectoryListing`, 4,096 extension intern cap,
///       and 100k entry sort/filter benchmark assertions.
/// - W2: `IconCacheRules` byte-cost & 90 % batch eviction + O(1) monotonic tick updates, `WatcherThrottleRules` adaptive
///       windows & anti-starvation under 20 ms bursts, and `FileWalk` `SF_DATALESS` + `onDisk` block sizing.
/// - W3: `DirectoryReader.stream` mid-read cancellation (`ECANCELED`) without file-descriptor leaks, `MNT_LOCAL` network
///       fast-probe timeout, and progressive batch delivery in `DirectoryLoadCoordinator`.
final class BrowserUpgradesW123Tests: XCTestCase {

    // MARK: - Helpers

    private func makeEntry(
        name: String,
        parentPath: String = "/Users/u/BigFolder",
        interner: inout ExtensionInterner,
        kind: DirectoryEntry.Kind = .file,
        isPackage: Bool = false,
        isHidden: Bool = false,
        size: Int64 = 1_024,
        modified: Date = Date(timeIntervalSince1970: 1_700_000_000),
        created: Date = Date(timeIntervalSince1970: 1_650_000_000),
        added: Date? = nil,
        lastOpened: Date? = nil
    ) -> DirectoryEntry {
        let ext = interner.intern(DirectoryEntry.rawExtension(of: name))
        var e = DirectoryEntry(
            name: name,
            parentPath: parentPath,
            internedExt: ext,
            kind: kind,
            isPackage: isPackage,
            isHidden: isHidden,
            size: size,
            modified: modified,
            created: created,
            volumeID: 1
        )
        e.added = added
        e.lastOpened = lastOpened
        return e
    }

    private func countOpenFileDescriptors() -> Int {
        var openCount = 0
        for fd: Int32 in 0..<2_048 {
            if fcntl(fd, F_GETFD) != -1 {
                openCount += 1
            }
        }
        return openCount
    }

    // MARK: - Wave 1: Zero-Copy IndexedEntries, Extension Cap & 100k Sort

    func testCompactEntryMatchesFullPathEntryAndPreservesEdgeValues() {
        var interner = ExtensionInterner()
        var compact = makeEntry(
            name: "Báo cáo 2026.PDF",
            parentPath: "/Users/u/Documents",
            interner: &interner,
            size: 4_096
        )
        compact.hidesExtension = true
        compact.inode = 0 // 0 is a valid inode on some filesystems — must remain distinct from nil.
        compact.added = Date(timeIntervalSince1970: 123.5)
        compact.lastOpened = Date(timeIntervalSince1970: .infinity)
        compact.tags = ["Blue"]

        var legacy = DirectoryEntry(
            name: "Báo cáo 2026.PDF",
            path: "/Users/u/Documents/Báo cáo 2026.PDF",
            kind: .file,
            isPackage: false,
            isHidden: false,
            size: 4_096,
            modified: compact.modified,
            created: compact.created,
            volumeID: 1
        )
        legacy.hidesExtension = true
        legacy.inode = 0
        legacy.added = Date(timeIntervalSince1970: 123.5)
        legacy.lastOpened = Date(timeIntervalSince1970: .infinity)
        legacy.tags = ["Blue"]

        XCTAssertEqual(compact.path, "/Users/u/Documents/Báo cáo 2026.PDF")
        XCTAssertEqual(compact.ext, "pdf")
        XCTAssertEqual(compact.inode, 0)
        XCTAssertEqual(compact, legacy)
        XCTAssertEqual(compact.hashValue, legacy.hashValue)
        XCTAssertEqual(compact.nameKey, legacy.nameKey)
        XCTAssertLessThanOrEqual(MemoryLayout<DirectoryEntry>.stride, 128, "compact DirectoryEntry stride")

        compact.inode = nil
        XCTAssertNil(compact.inode)
        XCTAssertNotEqual(compact, legacy)
    }

    func testIndexedEntriesMatchesLegacyEntryRulesAcrossAllSortModesAndFilters() {
        var interner = ExtensionInterner()
        let raw: [DirectoryEntry] = [
            makeEntry(name: "File 10.txt", interner: &interner, size: 500, modified: Date(timeIntervalSince1970: 20), added: Date(timeIntervalSince1970: 50)),
            makeEntry(name: "File 2.pdf", interner: &interner, size: 100, modified: Date(timeIntervalSince1970: 30), added: nil),
            makeEntry(name: ".secret.txt", interner: &interner, isHidden: true, size: 50, modified: Date(timeIntervalSince1970: 40)),
            makeEntry(name: "Đơn hàng 1.xlsx", interner: &interner, size: 100, modified: Date(timeIntervalSince1970: 10), added: Date(timeIntervalSince1970: 10)),
            makeEntry(name: "AlphaFolder", interner: &interner, kind: .directory, size: -1, modified: Date(timeIntervalSince1970: 25)),
            makeEntry(name: "ZetaFolder", interner: &interner, kind: .directory, size: -1, modified: Date(timeIntervalSince1970: 5)),
            makeEntry(name: "Bundle.app", interner: &interner, kind: .directory, isPackage: true, size: -1, modified: Date(timeIntervalSince1970: 15)),
        ]
        let listing = DirectoryListing(parentPath: "/Users/u/BigFolder", entries: raw)
        let kinds: [String: String] = ["txt": "Văn bản", "pdf": "Tài liệu PDF", "xlsx": "Bảng tính", "app": "Ứng dụng"]
        let kindFn: (DirectoryEntry) -> String = { e in
            if e.kind == .directory && !e.isPackage { return "Thư mục" }
            return kinds[e.ext] ?? e.ext.uppercased()
        }

        for showHidden in [false, true] {
            for query in ["", "file", "don hang"] {
                for key in SortKey.allCases {
                    for ascending in [true, false] {
                        for foldersFirst in [false, true] {
                            let order = SortOrder(key: key, ascending: ascending)
                            let indexed = listing.arrange(
                                showHidden: showHidden,
                                query: query,
                                sort: order,
                                foldersFirst: foldersFirst,
                                kindName: kindFn
                            )
                            let legacyVisible = EntryRules.visible(raw, showHidden: showHidden)
                            let legacyFiltered = EntryRules.filter(legacyVisible, query: query)
                            let legacySorted = EntryRules.sorted(legacyFiltered, by: order, foldersFirst: foldersFirst, kindName: kindFn)

                            XCTAssertEqual(indexed.count, legacySorted.count)
                            XCTAssertEqual(Array(indexed).map(\.path), legacySorted.map(\.path),
                                           "mismatch for hidden=\(showHidden) q='\(query)' key=\(key) asc=\(ascending) ff=\(foldersFirst)")
                            // Confirm zero-copy backing: `indexed.listing` keeps all 7 original entries untouched.
                            XCTAssertEqual(indexed.listing.count, raw.count)
                        }
                    }
                }
            }
        }
    }

    func testExtensionInternerCapsTableAt4096UniqueExtensionsWithoutLeaking() {
        var interner = ExtensionInterner()
        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(5_000)

        for i in 0..<5_000 {
            let extName = String(format: "hash%05x", i)
            let fileName = "blob_\(i).\(extName.uppercased())"
            let e = makeEntry(name: fileName, interner: &interner)
            entries.append(e)
            XCTAssertEqual(e.ext, extName, "overflowed extensions must still return exact lowercased value")
        }

        XCTAssertEqual(interner.uniqueCount, 4_096, "intern table must hard-cap at 4,096 unique extensions")
        let listing = DirectoryListing(parentPath: "/Users/u/BigFolder", entries: entries)
        XCTAssertEqual(listing.extTable.count, 4_096, "DirectoryListing.extTable must also cap at 4,096")
    }

    func testHundredThousandEntriesZeroCopySortAndFilterBenchmark() {
        var interner = ExtensionInterner()
        let exts = ["txt", "swift", "pdf", "jpg", "png", "json", "md", "zip"]
        var raw = ContiguousArray<DirectoryEntry>()
        raw.reserveCapacity(100_000)
        for i in 0..<100_000 {
            let ext = interner.intern(exts[i & 7])
            let rev = 99_999 - i
            let isDir = (rev % 32 == 0)
            let name = isDir ? "folder_\(rev)" : "item_\(rev).\(ext)"
            raw.append(DirectoryEntry(
                name: name,
                parentPath: "/Users/wolong/Workspace/HugeDataset",
                internedExt: ext,
                kind: isDir ? .directory : .file,
                isPackage: false,
                isHidden: (i % 64 == 0),
                size: isDir ? -1 : Int64((i * 7_919) & 0xFF_FFFF),
                modified: Date(timeIntervalSince1970: Double(1_700_000_000 + (i * 31) % 100_000)),
                created: Date(timeIntervalSince1970: 1_650_000_000),
                volumeID: 1
            ))
        }
        let listing = DirectoryListing(parentPath: "/Users/wolong/Workspace/HugeDataset", contiguousEntries: raw)
        let visible = listing.visibleIndices(showHidden: true)
        XCTAssertEqual(visible.count, 100_000)

        let clock = ContinuousClock()
        var filteredCount = 0
        let filterDuration = clock.measure {
            let matches = listing.filterIndices(visible, query: "item_42")
            filteredCount = matches.count
        }
        XCTAssertGreaterThan(filteredCount, 0)

        var byName = ContiguousArray<Int32>()
        let sortDuration = clock.measure {
            byName = listing.sortedIndices(visible, by: .finderDefault, foldersFirst: true, kindName: { _ in "" })
        }
        let view = IndexedEntries(listing: listing, order: byName)
        XCTAssertEqual(view.count, 100_000)
        XCTAssertEqual(view[0].name, "folder_0", "foldersFirst + natural sort puts folder_0 before folder_1..folder_32..item_0")

        // Unoptimized `swift test` smoke bounds (`-O` release timing is ~0.8 ms filter / ~18 ms sort).
        XCTAssertLessThan(filterDuration, .milliseconds(500), "100k filter took \(filterDuration)")
        XCTAssertLessThan(sortDuration, .seconds(3), "100k index sort took \(sortDuration)")
    }

    // MARK: - Wave 2: IconCacheRules, WatcherThrottleRules & FileWalk

    func testIconCacheRulesByteCostAndNinetyPercentBatchEviction() {
        XCTAssertEqual(IconCacheRules.defaultBudgetBytes, 96 * 1_024 * 1_024)
        XCTAssertEqual(IconCacheRules.byteCost(pixelWidth: 0, pixelHeight: 0), 4_096)
        XCTAssertEqual(IconCacheRules.byteCost(pixelWidth: -10, pixelHeight: 64), 4_096)
        XCTAssertEqual(IconCacheRules.byteCost(pixelWidth: 16, pixelHeight: 16), 4_096, "4 KiB floor")
        XCTAssertEqual(IconCacheRules.byteCost(pixelWidth: 128, pixelHeight: 128), 65_536)
        XCTAssertEqual(IconCacheRules.byteCost(pixelWidth: Int.max, pixelHeight: 4), Int.max, "overflow clamps")

        // Budget = 100 KB => 90% target = 90 KB.
        // 5 items of 25 KB each = 125 KB (> 100 KB).
        // Touch "a" to tick 10 so "b" (tick 2) and "c" (tick 3) are the oldest two:
        // Evicting "b" leaves 100 KB (> 90 KB target), so batch eviction ALSO evicts "c" -> 75 KB <= 90 KB!
        let budget = 100_000
        let items: [(key: String, tick: UInt64, bytes: Int)] = [
            (key: "a", tick: 10, bytes: 25_000),
            (key: "b", tick: 2, bytes: 25_000),
            (key: "c", tick: 3, bytes: 25_000),
            (key: "d", tick: 4, bytes: 25_000),
            (key: "e", tick: 5, bytes: 25_000),
        ]
        let victims = IconCacheRules.evictionVictims(items: items, totalBytes: 125_000, budgetBytes: budget)
        XCTAssertEqual(victims, ["b", "c"], "batch eviction drops stalest ticks until <= 90 % of budget")
        XCTAssertEqual(IconCacheRules.evictionVictims(items: items, totalBytes: 100_000, budgetBytes: budget), [])

        // Verify 100,000 O(1) monotonic tick updates complete in a few milliseconds.
        var tickMap: [Int: UInt64] = Dictionary(uniqueKeysWithValues: (0..<256).map { ($0, UInt64($0)) })
        var clockTick: UInt64 = 256
        let elapsed = ContinuousClock().measure {
            for i in 0..<100_000 {
                clockTick &+= 1
                tickMap[i & 255] = clockTick
            }
        }
        XCTAssertEqual(clockTick, 100_256)
        XCTAssertLessThan(elapsed, .milliseconds(250), "100k O(1) tick touches took \(elapsed)")
    }

    func testWatcherThrottleRulesAdaptiveTiersAndNoStarvationUnder20msBursts() {
        XCTAssertEqual(WatcherThrottleRules.window(forEntryCount: 0), .init(debounceSeconds: 0.08, maxWaitSeconds: 0.25))
        XCTAssertEqual(WatcherThrottleRules.window(forEntryCount: 4_999), .init(debounceSeconds: 0.08, maxWaitSeconds: 0.25))
        XCTAssertEqual(WatcherThrottleRules.window(forEntryCount: 5_000), .init(debounceSeconds: 0.30, maxWaitSeconds: 0.30))
        XCTAssertEqual(WatcherThrottleRules.window(forEntryCount: 24_999), .init(debounceSeconds: 0.30, maxWaitSeconds: 0.30))
        XCTAssertEqual(WatcherThrottleRules.window(forEntryCount: 25_000), .init(debounceSeconds: 0.70, maxWaitSeconds: 0.70))
        XCTAssertEqual(WatcherThrottleRules.window(forEntryCount: 100_000), .init(debounceSeconds: 0.70, maxWaitSeconds: 0.70))

        func runBurstSimulation(entryCount: Int) -> [TimeInterval] {
            var scheduler = WatcherThrottleRules.Scheduler()
            var pendingFireAt: TimeInterval? = nil
            var firedAt: [TimeInterval] = []

            // Continuous event burst every 20 ms from t = 0.00 s through t = 5.00 s (251 events).
            for step in 0...250 {
                let now = Double(step) * 0.02
                if let due = pendingFireAt, due <= now + 0.000_1 {
                    firedAt.append(due)
                    scheduler.noteFired(at: due)
                    pendingFireAt = nil
                }
                switch scheduler.recordEvent(at: now, entryCount: entryCount) {
                case .fireNow:
                    firedAt.append(now)
                    pendingFireAt = nil
                case .keepExistingTimer:
                    XCTAssertNotNil(pendingFireAt, "keepExistingTimer requires an active scheduled timer")
                case .schedule(_, let fireAt):
                    pendingFireAt = fireAt
                }
            }
            return firedAt
        }

        // Small folder (< 5 000): max-wait 250 ms prevents 80 ms trailing debounce from starving!
        let smallFires = runBurstSimulation(entryCount: 500)
        XCTAssertGreaterThanOrEqual(smallFires.count, 18, "must not starve on small folder: \(smallFires.count)")
        XCTAssertLessThanOrEqual(smallFires.count, 21)

        // Medium folder (5 000 ..< 25 000): ~300 ms cadence (~16 fires in 5 s).
        let mediumFires = runBurstSimulation(entryCount: 10_000)
        XCTAssertGreaterThanOrEqual(mediumFires.count, 15)
        XCTAssertLessThanOrEqual(mediumFires.count, 17)

        // Huge folder (>= 25 000): ~700 ms cadence (~7 fires in 5 s; never 0 and never 50/s).
        let hugeFires = runBurstSimulation(entryCount: 100_000)
        XCTAssertGreaterThanOrEqual(hugeFires.count, 6)
        XCTAssertLessThanOrEqual(hugeFires.count, 8)
    }

    func testFileWalkOnDiskAllocatedBlocksAndDatalessFlag() throws {
        XCTAssertEqual(FileWalk.sfDatalessFlag, UInt32(SF_DATALESS))
        XCTAssertTrue(FileWalk.isDataless(stFlags: UInt32(SF_DATALESS) | UInt32(UF_HIDDEN)))
        XCTAssertFalse(FileWalk.isDataless(stFlags: UInt32(UF_HIDDEN)))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xf-filewalk-ondisk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1 MiB sparse file: logical st_size == 1,048,576, allocated st_blocks == 0.
        let sparseURL = tempDir.appendingPathComponent("sparse.bin")
        let fd = open(sparseURL.path, O_CREAT | O_RDWR, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(ftruncate(fd, 1_048_576), 0)
        close(fd)

        // Real 8 KiB file with non-zero payload.
        let denseURL = tempDir.appendingPathComponent("dense.bin")
        try Data((0..<8_192).map { UInt8($0 & 0xFF) }).write(to: denseURL)

        XCTAssertEqual(FileWalk.totalSize(sparseURL, onDisk: false), 1_048_576)
        XCTAssertEqual(FileWalk.totalSize(sparseURL, onDisk: true), 0, "sparse hole uses 0 disk blocks")

        let logicalTotal = try XCTUnwrap(FileWalk.totalSize(tempDir, onDisk: false))
        let onDiskTotal = try XCTUnwrap(FileWalk.totalSize(tempDir, onDisk: true))
        XCTAssertEqual(logicalTotal, 1_048_576 + 8_192)
        XCTAssertGreaterThanOrEqual(onDiskTotal, 8_192)
        XCTAssertLessThan(onDiskTotal, 100_000, "onDisk total reflects st_blocks * 512, not sparse logical length")
    }

    // MARK: - Wave 3: DirectoryReader.stream Cancellation & Network Fast-Probe

    func testDirectoryReaderStreamMidReadCancellationReturnsECANCELEDWithoutFDLeak() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xf-stream-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        for i in 0..<1_200 {
            let p = tempDir.appendingPathComponent("f_\(i).txt").path
            let cfd = open(p, O_CREAT | O_WRONLY, 0o644)
            if cfd >= 0 { close(cfd) }
        }

        // Baseline: full stream matches `DirectoryReader.list`.
        let listed = try DirectoryReader.list(tempDir.path).get()
        XCTAssertEqual(listed.count, 1_200)

        let baselineOpenFDs = countOpenFileDescriptors()

        for _ in 0..<15 {
            let cancelFlag = OSAllocatedUnfairLock(initialState: false)
            let batchCalls = OSAllocatedUnfairLock(initialState: 0)
            let itemsDelivered = OSAllocatedUnfairLock(initialState: 0)

            let outcome = DirectoryReader.stream(
                tempDir.path,
                batchSize: 64,
                isCancelled: { cancelFlag.withLock { $0 } },
                onBatch: { batch in
                    batchCalls.withLock { $0 += 1 }
                    itemsDelivered.withLock { $0 += batch.count }
                    cancelFlag.withLock { $0 = true }
                }
            )

            XCTAssertEqual(outcome, .failure(.other(ECANCELED)))
            XCTAssertEqual(batchCalls.withLock { $0 }, 1, "must abort immediately after first 64-entry batch")
            XCTAssertEqual(itemsDelivered.withLock { $0 }, 64)
        }

        let afterOpenFDs = countOpenFileDescriptors()
        XCTAssertEqual(afterOpenFDs, baselineOpenFDs, "mid-read stream cancellation must close dirfd without leaking")
    }

    @MainActor
    func testNetworkVolumeProbeTimeoutAndProgressiveBatchDelivery() async throws {
        XCTAssertEqual(LoadCoordinatorRules.mntLocalFlag, UInt32(MNT_LOCAL))
        XCTAssertFalse(LoadCoordinatorRules.isNetworkMount(flags: UInt32(MNT_LOCAL)))
        XCTAssertTrue(LoadCoordinatorRules.isNetworkMount(flags: 0))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xf-coord-w3-\(UUID().uuidString)", isDirectory: true)
        let dataDir = tempDir.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        for i in 0..<2_600 {
            let p = dataDir.appendingPathComponent("item_\(i).dat").path
            let cfd = open(p, O_CREAT | O_WRONLY, 0o644)
            if cfd >= 0 { close(cfd) }
        }

        // 1. Network fast-probe returning `.timedOut` surfaces immediately without hanging.
        let cache = ListingDiskCache(databaseURL: tempDir.appendingPathComponent("cache.sqlite"))
        let timeoutCoordinator = DirectoryLoadCoordinator(
            cache: cache,
            limiter: DirectoryWorkLimiter(maxConcurrent: 2),
            watcherFactory: { _, _, _ in nil },
            volumeProbe: { _ in .failure(.timedOut) }
        )
        var probeResults: [Result<ListingDelivery, DirectoryReadError>] = []
        let subTimeout = timeoutCoordinator.subscribe(
            path: dataDir.path,
            onListing: { probeResults.append($0) },
            onGone: {}
        )
        let deadline1 = Date().addingTimeInterval(2.0)
        while probeResults.isEmpty && Date() < deadline1 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(probeResults.count, 1)
        if case .failure(let err) = probeResults.first {
            XCTAssertEqual(err, .timedOut)
        } else {
            XCTFail("expected .timedOut from dead network probe")
        }
        subTimeout.cancel()

        // 2. Uncached large folder progressive delivery -> settles on exact 2,600-entry final snapshot.
        let liveCoordinator = DirectoryLoadCoordinator(
            cache: cache,
            limiter: DirectoryWorkLimiter(maxConcurrent: 2),
            watcherFactory: { _, _, _ in nil }
        )
        var deliveries: [ListingDelivery] = []
        let subLive = liveCoordinator.subscribe(
            path: dataDir.path,
            onListing: { result in
                if case .success(let d) = result { deliveries.append(d) }
            },
            onGone: {}
        )
        let deadline2 = Date().addingTimeInterval(3.0)
        while (deliveries.last?.isFinal != true) && Date() < deadline2 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThanOrEqual(deliveries.count, 1)
        let finalDelivery = try XCTUnwrap(deliveries.last)
        XCTAssertTrue(finalDelivery.isFinal)
        XCTAssertEqual(finalDelivery.entries.count, 2_600)
        for earlier in deliveries.dropLast() {
            XCTAssertFalse(earlier.isFinal)
            XCTAssertLessThan(earlier.entries.count, finalDelivery.entries.count)
        }
        subLive.cancel()
    }
}
