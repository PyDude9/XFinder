import XCTest
import Foundation
import os

final class CopyPlanRulesTests: XCTestCase {

    // MARK: - Schedule: >= 8 MiB priority + folder-spreading round-robin

    func testSchedulePlacesLargeFilesFirstDescendingThenInterleavesSmallFilesAcrossFolders() {
        let mib: Int64 = 1024 * 1024
        let items: [CopyPlanRules.TransferItem] = [
            .init(sourcePath: "/s/A/a1.txt", destinationPath: "/d/A/a1.txt", size: 1_024, parentDir: "/d/A"),
            .init(sourcePath: "/s/A/a2.txt", destinationPath: "/d/A/a2.txt", size: 2_048, parentDir: "/d/A"),
            .init(sourcePath: "/s/A/a3.txt", destinationPath: "/d/A/a3.txt", size: 4_096, parentDir: "/d/A"),
            .init(sourcePath: "/s/B/b1.txt", destinationPath: "/d/B/b1.txt", size: 512, parentDir: "/d/B"),
            .init(sourcePath: "/s/big8.bin", destinationPath: "/d/big8.bin", size: 8 * mib, parentDir: "/d"),
            .init(sourcePath: "/s/B/b2.txt", destinationPath: "/d/B/b2.txt", size: 8 * mib - 1, parentDir: "/d/B"),
            .init(sourcePath: "/s/C/c1.txt", destinationPath: "/d/C/c1.txt", size: 128, parentDir: "/d/C"),
            .init(sourcePath: "/s/C/c2.txt", destinationPath: "/d/C/c2.txt", size: 256, parentDir: "/d/C"),
            .init(sourcePath: "/s/big32.bin", destinationPath: "/d/big32.bin", size: 32 * mib, parentDir: "/d"),
            .init(sourcePath: "/s/big8_second.bin", destinationPath: "/d/big8_second.bin", size: 8 * mib, parentDir: "/d")
        ]

        let scheduled = CopyPlanRules.schedule(items: items)
        XCTAssertEqual(scheduled.count, items.count)

        // 1. Large files (>= 8 MiB) come first, largest first, preserving original order on size ties.
        XCTAssertEqual(
            Array(scheduled.prefix(3)).map(\.destinationPath),
            ["/d/big32.bin", "/d/big8.bin", "/d/big8_second.bin"]
        )

        // 2. Small files (< 8 MiB, including 8 MiB - 1) interleave round-robin across /d/A, /d/B, /d/C.
        XCTAssertEqual(
            Array(scheduled.dropFirst(3)).map(\.destinationPath),
            [
                "/d/A/a1.txt", "/d/B/b1.txt", "/d/C/c1.txt",
                "/d/A/a2.txt", "/d/B/b2.txt", "/d/C/c2.txt",
                "/d/A/a3.txt"
            ]
        )
    }

    func testSchedule10kItemsConservesAllFilesAndSpreadsAdjacentDirectories() {
        var input: [CopyPlanRules.TransferItem] = []
        input.reserveCapacity(5_000)
        for folder in 0..<50 {
            let parent = "/vol/dst/dir_\(folder)"
            for file in 0..<100 {
                input.append(
                    .init(
                        sourcePath: "/vol/src/dir_\(folder)/f_\(file).dat",
                        destinationPath: "\(parent)/f_\(file).dat",
                        size: 4_096,
                        parentDir: parent
                    )
                )
            }
        }

        let scheduled = CopyPlanRules.schedule(items: input)
        XCTAssertEqual(scheduled.count, 5_000)
        XCTAssertEqual(Set(scheduled.map(\.destinationPath)).count, 5_000)

        // First 50 items must hit all 50 distinct destination directories (zero adjacent directory lock contention).
        let firstWaveFolders = Set(scheduled.prefix(50).map(\.parentDir))
        XCTAssertEqual(firstWaveFolders.count, 50)
    }

    func testWorkerCountBounds() {
        XCTAssertEqual(CopyPlanRules.workerCount(isSlowOrNetworkVolume: true), 4)
        XCTAssertEqual(CopyPlanRules.workerCount(isSlowOrNetworkVolume: false), 8)
    }

    // MARK: - Pre-flight conflict detection

    func testDetectConflictsHandlesExistingTargetsTimestampsFolderRulesAndIntraBatchCollisions() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let tNewer = t0.addingTimeInterval(5)
        let tSlightlyNewer = t0.addingTimeInterval(1.5)

        let existing: [String: CopyPlanRules.ExistingTarget] = [
            "/dst/doc.pdf": .init(destinationPath: "/dst/doc.pdf", size: 1_000, modified: t0, isFolder: false),
            "/dst/Photos": .init(destinationPath: "/dst/Photos", size: 0, modified: t0, isFolder: true),
            "/dst/same.txt": .init(destinationPath: "/dst/same.txt", size: 200, modified: t0, isFolder: false)
        ]

        let candidates: [CopyPlanRules.CandidateItem] = [
            .init(sourcePath: "/src/doc.pdf", sourceSize: 2_000, sourceModified: tNewer, sourceIsFolder: false),
            .init(sourcePath: "/src/Photos", sourceSize: 0, sourceModified: t0, sourceIsFolder: true),
            .init(sourcePath: "/dst/same.txt", sourceSize: 200, sourceModified: t0, sourceIsFolder: false),
            .init(sourcePath: "/src1/fresh.txt", sourceSize: 100, sourceModified: t0, sourceIsFolder: false),
            .init(sourcePath: "/src2/FRESH.txt", sourceSize: 300, sourceModified: tSlightlyNewer, sourceIsFolder: false)
        ]

        // APFS (coarseTimestamps == false): 1.5s difference counts as newer.
        let apfsConflicts = CopyPlanRules.detectConflicts(
            items: candidates,
            destinationFolder: "/dst",
            coarseTimestamps: false,
            existingTarget: { existing[$0] }
        )
        XCTAssertEqual(apfsConflicts.map(\.sourcePath), [
            "/src/doc.pdf",
            "/src/Photos",
            "/dst/same.txt",
            "/src2/FRESH.txt"
        ])
        XCTAssertTrue(apfsConflicts[0].replaceAllowed)
        XCTAssertTrue(apfsConflicts[0].sourceIsNewer)
        XCTAssertFalse(apfsConflicts[0].destinationIsNewer)

        // Folder-vs-folder never allows destructive file-level Replace.
        XCTAssertFalse(apfsConflicts[1].replaceAllowed)
        XCTAssertEqual(CopyPlanRules.effectiveChoice(.replace, replaceAllowed: apfsConflicts[1].replaceAllowed), .keepBoth)

        // Same path never allows self-overwrite Replace.
        XCTAssertFalse(apfsConflicts[2].replaceAllowed)

        // Intra-batch case-insensitive collision detected on second FRESH.txt.
        XCTAssertTrue(apfsConflicts[3].replaceAllowed)
        XCTAssertTrue(apfsConflicts[3].sourceIsNewer)

        // exFAT (coarseTimestamps == true): 1.5s gap is within 2s resolution, so not marked newer.
        let exfatConflicts = CopyPlanRules.detectConflicts(
            items: candidates,
            destinationFolder: "/dst",
            coarseTimestamps: true,
            existingTarget: { existing[$0] }
        )
        XCTAssertFalse(exfatConflicts[3].sourceIsNewer)
    }

    // MARK: - Speed limiter token-bucket math (<= 150 ms slices)

    func testDelayForChunkCapsSlicesAt150Milliseconds() {
        let tenMiB: Int64 = 10 * 1024 * 1024
        XCTAssertEqual(CopyPlanRules.delayForChunk(bytes: tenMiB, limitBytesPerSec: nil), 0)
        XCTAssertEqual(CopyPlanRules.delayForChunk(bytes: tenMiB, limitBytesPerSec: 0), 0)
        XCTAssertEqual(CopyPlanRules.delayForChunk(bytes: 0, limitBytesPerSec: tenMiB), 0)

        // 512 KiB at 10 MiB/s = 0.05s (< 150 ms cap).
        let shortDelay = CopyPlanRules.delayForChunk(bytes: 512 * 1024, limitBytesPerSec: tenMiB)
        XCTAssertEqual(shortDelay, 0.05, accuracy: 0.001)

        // 10 MiB at 10 MiB/s = 1.0s raw debt, but single slice MUST cap at <= 0.15s (150 ms).
        let capped = CopyPlanRules.delayForChunk(bytes: tenMiB, limitBytesPerSec: tenMiB)
        XCTAssertEqual(capped, 0.15, accuracy: 0.0001)

        // Full 1.0s wait decomposes into 7 slices, every single one <= 150 ms.
        let slices = CopyPlanRules.delaySlices(totalDelay: 1.0)
        XCTAssertEqual(slices.count, 7)
        XCTAssertTrue(slices.allSatisfy { $0 <= CopyPlanRules.maxThrottleSliceSeconds + 1e-9 })
        XCTAssertEqual(slices.reduce(0, +), 1.0, accuracy: 1e-6)
    }

    func testTokenBucketCoordinatesConcurrentWorkersAndRefillsCleanly() {
        let limit: Int64 = 10 * 1024 * 1024 // 10 MiB/s
        let oneMiB: Int64 = 1 * 1024 * 1024
        var bucket = CopyPlanRules.TokenBucket(initialTokensBytes: 0, now: 100.0)

        // Worker 1 transfers 1 MiB at t = 100.0 -> 0.10 s wait.
        let w1 = CopyPlanRules.consumeChunk(bytes: oneMiB, limitBytesPerSec: limit, bucket: &bucket, now: 100.0)
        XCTAssertEqual(w1.totalWaitSeconds, 0.10, accuracy: 0.001)
        XCTAssertEqual(w1.slices.count, 1)

        // Worker 2 transfers 2 MiB at t = 100.0 -> cumulative debt 3 MiB = 0.30 s -> two 150 ms slices.
        let w2 = CopyPlanRules.consumeChunk(bytes: 2 * oneMiB, limitBytesPerSec: limit, bucket: &bucket, now: 100.0)
        XCTAssertEqual(w2.totalWaitSeconds, 0.30, accuracy: 0.001)
        XCTAssertEqual(w2.slices.count, 2)
        XCTAssertTrue(w2.slices.allSatisfy { $0 <= 0.15 + 1e-9 })

        // After 0.55 s elapsed, debt (3 MiB) is paid off and burst caps at 2.5 MiB (0.25 s * 10 MiB/s).
        let w3 = CopyPlanRules.consumeChunk(bytes: oneMiB, limitBytesPerSec: limit, bucket: &bucket, now: 100.55)
        XCTAssertEqual(w3.totalWaitSeconds, 0, accuracy: 1e-6)
        XCTAssertTrue(w3.slices.isEmpty)
    }

    // MARK: - Staging path & orphan detection

    func testStagingPathFormatLongUTF8SafetyAndOrphanMatcher() {
        let staged = CopyPlanRules.stagingPath(for: "/Volumes/Work/Report.pdf", token: "a1b2c3d4")
        XCTAssertEqual(staged, "/Volumes/Work/.Report.pdf.xfinder-tmp-a1b2c3d4")
        XCTAssertTrue(CopyPlanRules.isStagingFileName(".Report.pdf.xfinder-tmp-a1b2c3d4"))

        // Long Vietnamese multi-byte name near 255-byte APFS limit stays <= 255 UTF-8 bytes and valid.
        let longName = String(repeating: "Báo_cáo_tổng_hợp_", count: 20) + ".pdf"
        let longStaged = CopyPlanRules.stagingPath(for: "/tmp/\(longName)", token: "deadbeef")
        let longComponent = (longStaged as NSString).lastPathComponent
        XCTAssertLessThanOrEqual(longComponent.utf8.count, 255)
        XCTAssertTrue(CopyPlanRules.isStagingFileName(longComponent))

        // Normal user dotfiles must NEVER match orphan cleanup.
        for safeName in [".gitignore", ".zshrc", ".DS_Store", "._Report.pdf", ".", "..", ".xfinder-tmp-abc", ".foo.xfinder-tmp-"] {
            XCTAssertFalse(CopyPlanRules.isStagingFileName(safeName), "\(safeName) must not be treated as a staging file")
        }
    }

    // MARK: - Integration & Positive Controls on /tmp/xf-w4-test-<uuid>

    private func makeTempRoot() throws -> String {
        let path = "/tmp/xf-w4-test-\(UUID().uuidString.lowercased())"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func deterministicData(seed: UInt8, count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = seed &+ UInt8(truncatingIfNeeded: i &* 31 &+ (i >> 7))
        }
        return Data(bytes)
    }

    func testAtomicReplaceHappyPathSwapsAtomicallyPreservesOldInTrashAndLeavesZeroTempFiles() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let workDir = (root as NSString).appendingPathComponent("dest")
        let trashDir = (root as NSString).appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: trashDir, withIntermediateDirectories: true)

        let srcPath = (root as NSString).appendingPathComponent("incoming.bin")
        let dstPath = (workDir as NSString).appendingPathComponent("target.bin")

        let oldBytes = deterministicData(seed: 0x11, count: 256 * 1024)
        let newBytes = deterministicData(seed: 0x99, count: 384 * 1024)
        try oldBytes.write(to: URL(fileURLWithPath: dstPath))
        try newBytes.write(to: URL(fileURLWithPath: srcPath))

        let outcome = await CopyPlanRules.executeAtomicReplace(
            destinationPath: dstPath,
            token: "cafe1234",
            stage: { tmpPath in
                let rc = copyfile(srcPath, tmpPath, nil, copyfile_flags_t(COPYFILE_ALL))
                guard rc == 0 else { return .failure("copyfile errno \(errno)") }
                return .success(bytes: Int64(newBytes.count))
            },
            verify: { tmpPath in
                (try? Data(contentsOf: URL(fileURLWithPath: tmpPath))) == newBytes
            },
            trashOld: { swappedTmpPath in
                let trashedPath = (trashDir as NSString).appendingPathComponent("target-old.bin")
                try? FileManager.default.moveItem(atPath: swappedTmpPath, toPath: trashedPath)
                return FileManager.default.fileExists(atPath: trashedPath) ? trashedPath : nil
            }
        )

        guard case .replaced(let copied, let swapped, let trashedOldPath) = outcome else {
            return XCTFail("Expected .replaced, got \(outcome)")
        }
        XCTAssertEqual(copied, Int64(newBytes.count))
        XCTAssertTrue(swapped, "APFS /tmp supports renamex_np(RENAME_SWAP)")
        XCTAssertNotNil(trashedOldPath)

        // Destination holds the exact new bytes; simulated Trash holds the exact old bytes for Undo recovery.
        let finalDestData = try Data(contentsOf: URL(fileURLWithPath: dstPath))
        XCTAssertEqual(finalDestData, newBytes)
        if let trashedOldPath {
            let trashedData = try Data(contentsOf: URL(fileURLWithPath: trashedOldPath))
            XCTAssertEqual(trashedData, oldBytes)
        }

        // Zero `.xfinder-tmp-*` files left behind in destination directory.
        let remainingNames = CopyPlanRules.directoryEntryNames(workDir) ?? []
        XCTAssertEqual(remainingNames, ["target.bin"])
        XCTAssertTrue(CopyPlanRules.orphanStagingPaths(in: workDir, entryNames: remainingNames).isEmpty)
    }

    func testAtomicReplaceFallsBackCleanlyToPOSIXRenameOnENOTSUPAndEINVAL() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        for simulatedErrno in [ENOTSUP, EINVAL] {
            let sub = (root as NSString).appendingPathComponent("errno-\(simulatedErrno)")
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
            let srcPath = (sub as NSString).appendingPathComponent("src.dat")
            let dstPath = (sub as NSString).appendingPathComponent("dst.dat")
            let oldBytes = deterministicData(seed: 0x22, count: 32 * 1024)
            let newBytes = deterministicData(seed: 0x77, count: 48 * 1024)
            try oldBytes.write(to: URL(fileURLWithPath: dstPath))
            try newBytes.write(to: URL(fileURLWithPath: srcPath))

            let outcome = await CopyPlanRules.executeAtomicReplace(
                destinationPath: dstPath,
                stage: { tmpPath in
                    let rc = copyfile(srcPath, tmpPath, nil, copyfile_flags_t(COPYFILE_ALL))
                    return rc == 0 ? .success(bytes: Int64(newBytes.count)) : .failure("errno \(errno)")
                },
                swap: { _, _ in simulatedErrno }
            )

            XCTAssertEqual(outcome, .replaced(bytes: Int64(newBytes.count), swapped: false, trashedOldPath: nil))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dstPath)), newBytes)
            let entries = CopyPlanRules.directoryEntryNames(sub) ?? []
            XCTAssertTrue(CopyPlanRules.orphanStagingPaths(in: sub, entryNames: entries).isEmpty)
        }
    }

    /// POSITIVE CONTROL: simulate mid-copy cancellation AND mid-copy failure during Replace after writing 50% of the
    /// incoming file to `.xfinder-tmp-*`. The original destination file MUST remain 100% byte-for-byte unchanged
    /// (including its inode) and `.xfinder-tmp-*` MUST be removed.
    func testPositiveControlMidCopyCancelAndFailureLeaveDestinationByteForByteIntact() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let dstDir = (root as NSString).appendingPathComponent("vault")
        try FileManager.default.createDirectory(atPath: dstDir, withIntermediateDirectories: true)
        let dstPath = (dstDir as NSString).appendingPathComponent("critical.db")

        let originalBytes = deterministicData(seed: 0x42, count: 512 * 1024)
        let incomingBytes = deterministicData(seed: 0xEE, count: 1024 * 1024)
        try originalBytes.write(to: URL(fileURLWithPath: dstPath))

        var beforeStat = stat()
        XCTAssertEqual(stat(dstPath, &beforeStat), 0)
        let originalInode = beforeStat.st_ino

        // 1. Mid-copy cancellation at 50% after writing 512 KiB of incoming data into staging file.
        let stagingExistedMidCopy = OSAllocatedUnfairLock(initialState: false)
        let cancelOutcome = await CopyPlanRules.executeAtomicReplace(
            destinationPath: dstPath,
            token: "cancel50",
            stage: { tmpPath in
                let half = incomingBytes.prefix(incomingBytes.count / 2)
                try? half.write(to: URL(fileURLWithPath: tmpPath))
                let exists = FileManager.default.fileExists(atPath: tmpPath)
                stagingExistedMidCopy.withLock { $0 = exists }
                return .cancelled
            }
        )

        XCTAssertTrue(stagingExistedMidCopy.withLock { $0 }, "Positive control must actually create partial .xfinder-tmp-* before cancelling")
        XCTAssertEqual(cancelOutcome, .cancelled)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dstPath)), originalBytes, "Original destination must be byte-for-byte unchanged on cancel")

        var afterCancelStat = stat()
        XCTAssertEqual(stat(dstPath, &afterCancelStat), 0)
        XCTAssertEqual(afterCancelStat.st_ino, originalInode, "Destination inode must never have been unlinked or replaced")
        XCTAssertEqual(CopyPlanRules.directoryEntryNames(dstDir), ["critical.db"])

        // 2. Mid-copy disk error (e.g. ENOSPC) after partial write.
        let failOutcome = await CopyPlanRules.executeAtomicReplace(
            destinationPath: dstPath,
            token: "enospc50",
            stage: { tmpPath in
                try? incomingBytes.prefix(128 * 1024).write(to: URL(fileURLWithPath: tmpPath))
                return .failure("copyfile errno \(ENOSPC)")
            }
        )
        XCTAssertEqual(failOutcome, .failed("copyfile errno \(ENOSPC)"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dstPath)), originalBytes)
        XCTAssertEqual(CopyPlanRules.directoryEntryNames(dstDir), ["critical.db"])

        // 3. Full write followed by SHA-256 verification mismatch before swap.
        let badVerifyOutcome = await CopyPlanRules.executeAtomicReplace(
            destinationPath: dstPath,
            token: "badhash1",
            stage: { tmpPath in
                try? incomingBytes.write(to: URL(fileURLWithPath: tmpPath))
                return .success(bytes: Int64(incomingBytes.count))
            },
            verify: { _ in false }
        )
        XCTAssertEqual(badVerifyOutcome, .failed("hash mismatch"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dstPath)), originalBytes)
        XCTAssertEqual(CopyPlanRules.directoryEntryNames(dstDir), ["critical.db"])
    }

    func testOrphanCleanupRemovesOnlyInterruptedStagingFilesDuringRecovery() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let orphan1 = CopyPlanRules.stagingPath(for: (root as NSString).appendingPathComponent("movie.mp4"), token: "11223344")
        let orphan2 = CopyPlanRules.stagingPath(for: (root as NSString).appendingPathComponent("archive.zip"), token: "aabbccdd")
        let gitignore = (root as NSString).appendingPathComponent(".gitignore")
        let appleDouble = (root as NSString).appendingPathComponent("._movie.mp4")
        let keeper = (root as NSString).appendingPathComponent("movie.mp4")

        for p in [orphan1, orphan2, gitignore, appleDouble, keeper] {
            FileManager.default.createFile(atPath: p, contents: Data("keep".utf8))
        }

        let unfinishedJob = UUID()
        let finishedJob = UUID()
        let entries: [JournalEntry] = [
            JournalEntry(job: unfinishedJob, kind: .copy, source: "/src/movie.mp4", destination: keeper, phase: .started, at: Date()),
            JournalEntry(job: finishedJob, kind: .copy, source: "/src/done.txt", destination: "/nonexistent/done.txt", phase: .done, at: Date())
        ]

        let candidateDirs = CopyPlanRules.candidateOrphanDirectories(from: entries)
        XCTAssertTrue(candidateDirs.contains((root as NSString).standardizingPath))

        let removed = CopyPlanRules.removeOrphanStagingFiles(in: candidateDirs)
        XCTAssertEqual(removed.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan2))

        // Legitimate dotfiles, AppleDouble files, and user files remain untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: gitignore))
        XCTAssertTrue(FileManager.default.fileExists(atPath: appleDouble))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keeper))
    }

    func testExpandCrossVolumeTreeCapturesDirectoriesAppleDoubleFilesAndSymlinks() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let srcRoot = (root as NSString).appendingPathComponent("srcTree")
        let dstRoot = (root as NSString).appendingPathComponent("dstTree")
        let emptyDir = (srcRoot as NSString).appendingPathComponent("emptySub")
        try FileManager.default.createDirectory(atPath: emptyDir, withIntermediateDirectories: true)

        for d in 0..<10 {
            let sub = (srcRoot as NSString).appendingPathComponent("folder_\(d)")
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
            for f in 0..<5 {
                let file = (sub as NSString).appendingPathComponent("item_\(f).txt")
                try Data("payload-\(d)-\(f)".utf8).write(to: URL(fileURLWithPath: file))
            }
        }
        let appleDouble = (srcRoot as NSString).appendingPathComponent("._resource")
        try Data([0, 5, 22, 7]).write(to: URL(fileURLWithPath: appleDouble))
        let linkPath = (srcRoot as NSString).appendingPathComponent("shortcut")
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: "folder_0/item_0.txt")

        let expanded = CopyPlanRules.expandCrossVolumeTree(source: srcRoot, destination: dstRoot)
        guard case .success(let tree) = expanded else {
            return XCTFail("Expected successful tree expansion, got \(expanded)")
        }

        // srcTree + emptySub + 10 folder_d = 12 directories; 50 regular files + 1 AppleDouble = 51 files; 1 symlink.
        XCTAssertEqual(tree.directories.count, 12)
        XCTAssertEqual(tree.files.count, 51)
        XCTAssertEqual(tree.symlinks.count, 1)
        XCTAssertTrue(tree.files.contains(where: { ($0.sourcePath as NSString).lastPathComponent == "._resource" }))

        let scheduled = CopyPlanRules.schedule(items: tree.files)
        XCTAssertEqual(scheduled.count, 51)
        // First 11 scheduled small files span all 11 distinct parent directories (srcRoot + 10 folder_d).
        XCTAssertEqual(Set(scheduled.prefix(11).map(\.parentDir)).count, 11)
    }

    func testParallelScheduledCopyPreservesReadOnlyDirectoryPermissionsAndMtimesAndScales100kSchedule() async throws {
        // 1. 100,000-item schedule scale check across 100 directories + large files.
        var hundredK: [CopyPlanRules.TransferItem] = []
        hundredK.reserveCapacity(100_000)
        for i in 0..<100_000 {
            let dir = "/vol/dst/b_\(i % 100)"
            let size: Int64 = (i % 1_000 == 0) ? (16 * 1024 * 1024) : 2_048
            hundredK.append(.init(sourcePath: "/vol/src/f_\(i)", destinationPath: "\(dir)/f_\(i)", size: size, parentDir: dir))
        }
        let tStart = ProcessInfo.processInfo.systemUptime
        let scheduled100k = CopyPlanRules.schedule(items: hundredK)
        let scheduleMs = (ProcessInfo.processInfo.systemUptime - tStart) * 1_000
        XCTAssertEqual(scheduled100k.count, 100_000)
        XCTAssertEqual(scheduled100k.prefix(100).filter { $0.size >= CopyPlanRules.largeFileThresholdBytes }.count, 100)
        XCTAssertLessThan(scheduleMs, 2_000, "100k folder-spreading schedule must stay fast even in Debug builds")

        // 2. Real parallel 8-worker folder-spreading directory copy on /tmp/xf-w4-test-<uuid>, including a 0555 folder.
        let root = try makeTempRoot()
        defer {
            // Restore write bits before cleanup so removeItem can delete the 0555 directory cleanly.
            if let enumerator = FileManager.default.enumerator(atPath: root) {
                for case let rel as String in enumerator {
                    chmod((root as NSString).appendingPathComponent(rel), 0o755)
                }
            }
            try? FileManager.default.removeItem(atPath: root)
        }

        let srcTree = (root as NSString).appendingPathComponent("src")
        let dstTree = (root as NSString).appendingPathComponent("dst")
        let fixedMtime = Date(timeIntervalSince1970: 1_700_123_456)

        for folder in 0..<20 {
            let sub = (srcTree as NSString).appendingPathComponent("sub_\(folder)")
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
            for file in 0..<15 {
                let p = (sub as NSString).appendingPathComponent("f_\(file).txt")
                try Data("content-\(folder)-\(file)".utf8).write(to: URL(fileURLWithPath: p))
            }
            try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: sub)
            if folder == 3 {
                XCTAssertEqual(chmod(sub, 0o555), 0)
            }
        }

        guard case .success(let plan) = CopyPlanRules.expandCrossVolumeTree(source: srcTree, destination: dstTree) else {
            return XCTFail("Expected tree expansion to succeed")
        }
        XCTAssertEqual(plan.files.count, 300)

        for dir in plan.directories {
            try FileManager.default.createDirectory(atPath: dir.destinationPath, withIntermediateDirectories: true)
        }
        let scheduled = CopyPlanRules.schedule(items: plan.files)
        let workerCount = CopyPlanRules.workerCount(isSlowOrNetworkVolume: false)
        XCTAssertEqual(workerCount, 8)

        let copiedCount = await withTaskGroup(of: Bool.self) { group -> Int in
            var idx = 0
            let initBatch = min(workerCount, scheduled.count)
            while idx < initBatch {
                let item = scheduled[idx]
                idx += 1
                group.addTask {
                    copyfile(item.sourcePath, item.destinationPath, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT | COPYFILE_XATTR)) == 0
                }
            }
            var ok = 0
            while let res = await group.next() {
                if res { ok += 1 }
                if idx < scheduled.count {
                    let item = scheduled[idx]
                    idx += 1
                    group.addTask {
                        copyfile(item.sourcePath, item.destinationPath, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT | COPYFILE_XATTR)) == 0
                    }
                }
            }
            return ok
        }
        XCTAssertEqual(copiedCount, 300)

        // Apply directory metadata bottom-up so both mtime and 0555 mode stick after children are written.
        for dir in plan.directories.reversed() {
            XCTAssertEqual(copyfile(dir.sourcePath, dir.destinationPath, nil, copyfile_flags_t(COPYFILE_METADATA)), 0)
        }

        let dstReadOnlySub = (dstTree as NSString).appendingPathComponent("sub_3")
        var st = stat()
        XCTAssertEqual(stat(dstReadOnlySub, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o555, "Bottom-up COPYFILE_METADATA preserves 0555 directory mode after writing children")
        XCTAssertEqual(Int64(st.st_mtimespec.tv_sec), Int64(fixedMtime.timeIntervalSince1970))
    }
}
