import Foundation

/// XF-T42 W4 — Pure planning, scheduling, speed-limiting, and atomic-replace primitives for `FileOperationQueue`:
/// 1. Pre-flight batch conflict detection (`detectConflicts`) so a batch copy/move asks once before writing bytes.
/// 2. Cross-volume parallel schedule (`schedule(items:)`): large files (`>= 8 MiB`) first to saturate sequential
///    bandwidth, followed by small files (`< 8 MiB`) interleaved round-robin across distinct `parentDir` buckets
///    (folder-spreading) to avoid destination directory lock contention across 4–8 workers.
/// 3. Token-bucket speed limiter math (`delayForChunk`, `consumeChunk`, `delaySlices`) capped to `<= 150 ms` slices
///    so cancel/pause stays responsive (`< 300 ms`).
/// 4. Safe atomic replace (`stagingPath`, `executeAtomicReplace`) + orphan `.xfinder-tmp-*` cleanup on crash recovery.
enum CopyPlanRules {
    static let largeFileThresholdBytes: Int64 = 8 * 1024 * 1024
    static let maxThrottleSliceSeconds: TimeInterval = 0.15
    static let minWorkers: Int = 4
    static let maxWorkers: Int = 8
    static let tempMarker: String = ".xfinder-tmp-"
    static let maxFileNameUTF8Bytes: Int = 255
    static let speedLimitPresetsMBPerSec: [Int] = [5, 10, 25, 50, 100]

    // MARK: - Pre-flight conflict detection

    struct CandidateItem: Equatable, Sendable {
        var sourcePath: String
        var sourceSize: Int64
        var sourceModified: Date
        var sourceIsFolder: Bool

        init(sourcePath: String, sourceSize: Int64, sourceModified: Date, sourceIsFolder: Bool) {
            self.sourcePath = sourcePath
            self.sourceSize = sourceSize
            self.sourceModified = sourceModified
            self.sourceIsFolder = sourceIsFolder
        }
    }

    struct ExistingTarget: Equatable, Sendable {
        var destinationPath: String
        var size: Int64
        var modified: Date
        var isFolder: Bool

        init(destinationPath: String, size: Int64, modified: Date, isFolder: Bool) {
            self.destinationPath = destinationPath
            self.size = size
            self.modified = modified
            self.isFolder = isFolder
        }
    }

    struct ConflictItem: Equatable, Identifiable, Sendable {
        var id: String { sourcePath }
        var sourcePath: String
        var destinationPath: String
        var sourceSize: Int64
        var sourceModified: Date
        var sourceIsFolder: Bool
        var sourceIsNewer: Bool
        var destinationSize: Int64
        var destinationModified: Date
        var destinationIsFolder: Bool
        var destinationIsNewer: Bool
        var replaceAllowed: Bool
    }

    /// Scans a batch of top-level sources against `destinationFolder` before any byte is written, detecting both
    /// collisions with items already on disk (`existingTarget`) and intra-batch name collisions (e.g. two sources
    /// from different folders sharing the same basename in a Drop Tray batch).
    static func detectConflicts(
        items: [CandidateItem],
        destinationFolder: String,
        coarseTimestamps: Bool = false,
        existingTarget: (String) -> ExistingTarget?
    ) -> [ConflictItem] {
        var conflicts: [ConflictItem] = []
        var claimedInBatch: [String: ExistingTarget] = [:]
        let standardizedDestFolder = (destinationFolder as NSString).standardizingPath

        for item in items {
            let name = (item.sourcePath as NSString).lastPathComponent
            guard !name.isEmpty else { continue }
            let destinationPath = (standardizedDestFolder as NSString).appendingPathComponent(name)
            let nameKey = name.precomposedStringWithCanonicalMapping.lowercased()

            let target = existingTarget(destinationPath) ?? claimedInBatch[nameKey]
            if let target {
                let samePath = (item.sourcePath as NSString).standardizingPath == (destinationPath as NSString).standardizingPath
                let replaceAllowed = !samePath
                    && FileOperationRules.replaceAllowed(sourceIsFolder: item.sourceIsFolder, destinationIsFolder: target.isFolder)
                let srcNewer = FileOperationRules.isNewer(item.sourceModified, than: target.modified, coarseTimestamps: coarseTimestamps)
                let dstNewer = FileOperationRules.isNewer(target.modified, than: item.sourceModified, coarseTimestamps: coarseTimestamps)
                conflicts.append(
                    ConflictItem(
                        sourcePath: item.sourcePath,
                        destinationPath: destinationPath,
                        sourceSize: item.sourceSize,
                        sourceModified: item.sourceModified,
                        sourceIsFolder: item.sourceIsFolder,
                        sourceIsNewer: srcNewer,
                        destinationSize: target.size,
                        destinationModified: target.modified,
                        destinationIsFolder: target.isFolder,
                        destinationIsNewer: dstNewer,
                        replaceAllowed: replaceAllowed
                    )
                )
            } else {
                claimedInBatch[nameKey] = ExistingTarget(
                    destinationPath: destinationPath,
                    size: item.sourceSize,
                    modified: item.sourceModified,
                    isFolder: item.sourceIsFolder
                )
            }
        }
        return conflicts
    }

    /// Coerces `.replace` to `.keepBoth` whenever `!replaceAllowed` (e.g. a folder collision inside a batch where
    /// the user chose "Replace All"), ensuring a folder tree is never destroyed by a file-level replace policy.
    static func effectiveChoice(_ requested: ConflictChoice, replaceAllowed: Bool) -> ConflictChoice {
        if requested == .replace, !replaceAllowed {
            return .keepBoth
        }
        return requested
    }

    // MARK: - Cross-volume parallel schedule (large-first + folder-spreading)

    struct TransferItem: Equatable, Sendable {
        var sourcePath: String
        var destinationPath: String
        var size: Int64
        var parentDir: String
        var rootSource: String

        init(
            sourcePath: String,
            destinationPath: String,
            size: Int64,
            parentDir: String? = nil,
            rootSource: String? = nil
        ) {
            self.sourcePath = sourcePath
            self.destinationPath = destinationPath
            self.size = size
            self.parentDir = parentDir ?? (destinationPath as NSString).deletingLastPathComponent
            self.rootSource = rootSource ?? sourcePath
        }
    }

    /// Schedules cross-volume file transfers:
    /// 1. Files `>= largeThreshold` (default 8 MiB) come first, ordered largest-first (stable on ties) to saturate
    ///    sequential link/bus throughput immediately.
    /// 2. Files `< largeThreshold` are grouped by `parentDir` and emitted round-robin across distinct `parentDir`s
    ///    (folder-spreading) so concurrent workers create entries in different destination directories.
    static func schedule(
        items: [TransferItem],
        largeThreshold: Int64 = largeFileThresholdBytes
    ) -> [TransferItem] {
        guard items.count > 1 else { return items }

        var indexedLarge: [(index: Int, item: TransferItem)] = []
        var bucketsByParent: [String: [TransferItem]] = [:]
        var parentOrder: [String] = []

        for (index, item) in items.enumerated() {
            if item.size >= largeThreshold {
                indexedLarge.append((index, item))
            } else {
                if bucketsByParent[item.parentDir] == nil {
                    parentOrder.append(item.parentDir)
                    bucketsByParent[item.parentDir] = []
                }
                bucketsByParent[item.parentDir]?.append(item)
            }
        }

        indexedLarge.sort { lhs, rhs in
            if lhs.item.size != rhs.item.size {
                return lhs.item.size > rhs.item.size
            }
            return lhs.index < rhs.index
        }

        var result: [TransferItem] = []
        result.reserveCapacity(items.count)
        for entry in indexedLarge {
            result.append(entry.item)
        }

        if !parentOrder.isEmpty {
            var cursors = Array(repeating: 0, count: parentOrder.count)
            var remainingSmall = items.count - indexedLarge.count
            while remainingSmall > 0 {
                for groupIdx in parentOrder.indices {
                    let dir = parentOrder[groupIdx]
                    guard let bucket = bucketsByParent[dir] else { continue }
                    let cursor = cursors[groupIdx]
                    if cursor < bucket.count {
                        result.append(bucket[cursor])
                        cursors[groupIdx] = cursor + 1
                        remainingSmall -= 1
                    }
                }
            }
        }

        return result
    }

    static func workerCount(isSlowOrNetworkVolume: Bool) -> Int {
        isSlowOrNetworkVolume ? minWorkers : maxWorkers
    }

    // MARK: - Token-bucket speed limiter math

    struct TokenBucket: Equatable, Sendable {
        var tokensBytes: Double
        var lastRefillUptime: TimeInterval

        init(initialTokensBytes: Double = 0, now: TimeInterval = 0) {
            self.tokensBytes = initialTokensBytes
            self.lastRefillUptime = now
        }

        static func burstCapacityBytes(limitBytesPerSec: Int64) -> Double {
            guard limitBytesPerSec > 0 else { return 0 }
            return min(Double(limitBytesPerSec) * 0.25, Double(4 * 1024 * 1024))
        }
    }

    /// Computes a single sleep slice (`<= maxSliceSeconds`, default 150 ms) for `bytes` given `limitBytesPerSec`
    /// and any currently `availableTokens`. Returns `0` when unlimited (`nil` or `<= 0`), non-positive `bytes`,
    /// or when `availableTokens` covers the chunk.
    static func delayForChunk(
        bytes: Int64,
        limitBytesPerSec: Int64?,
        availableTokens: Double = 0,
        maxSliceSeconds: TimeInterval = maxThrottleSliceSeconds
    ) -> TimeInterval {
        guard bytes > 0, let limit = limitBytesPerSec, limit > 0 else { return 0 }
        let clampedSlice = min(max(0.01, maxSliceSeconds), maxThrottleSliceSeconds)
        let debtBytes = Double(bytes) - max(0, availableTokens)
        guard debtBytes > 0 else { return 0 }
        let rawSeconds = debtBytes / Double(limit)
        return min(clampedSlice, rawSeconds)
    }

    /// Splits a total wait duration into slices each `<= maxSliceSeconds` (default 150 ms) so worker threads wake
    /// frequently and cancel/pause latency stays well below 300 ms even without condition broadcast.
    static func delaySlices(
        totalDelay: TimeInterval,
        maxSliceSeconds: TimeInterval = maxThrottleSliceSeconds
    ) -> [TimeInterval] {
        guard totalDelay > 0 else { return [] }
        let cap = min(max(0.01, maxSliceSeconds), maxThrottleSliceSeconds)
        var remaining = totalDelay
        var slices: [TimeInterval] = []
        while remaining > 1e-6 {
            let step = min(cap, remaining)
            slices.append(step)
            remaining -= step
        }
        return slices
    }

    /// Updates a shared multi-worker `TokenBucket` for a transferred chunk of `bytes` at monotonic `now`, returning
    /// the total required throttle delay for this worker and its `<= 150 ms` sleep slices.
    static func consumeChunk(
        bytes: Int64,
        limitBytesPerSec: Int64?,
        bucket: inout TokenBucket,
        now: TimeInterval,
        maxSliceSeconds: TimeInterval = maxThrottleSliceSeconds
    ) -> (totalWaitSeconds: TimeInterval, slices: [TimeInterval]) {
        guard bytes > 0, let limit = limitBytesPerSec, limit > 0 else {
            if now > bucket.lastRefillUptime {
                bucket.lastRefillUptime = now
            }
            bucket.tokensBytes = max(0, bucket.tokensBytes)
            return (0, [])
        }
        if now > bucket.lastRefillUptime {
            let elapsed = now - bucket.lastRefillUptime
            let burst = TokenBucket.burstCapacityBytes(limitBytesPerSec: limit)
            bucket.tokensBytes = min(burst, bucket.tokensBytes + elapsed * Double(limit))
            bucket.lastRefillUptime = now
        }
        bucket.tokensBytes -= Double(bytes)
        guard bucket.tokensBytes < 0 else { return (0, []) }
        let totalWait = (-bucket.tokensBytes) / Double(limit)
        return (totalWait, delaySlices(totalDelay: totalWait, maxSliceSeconds: maxSliceSeconds))
    }

    // MARK: - Staging paths & orphan `.xfinder-tmp-*` cleanup

    static func shortToken() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    }

    /// Hidden sibling path `.<name>.xfinder-tmp-<shortUUID>` in `destinationPath`'s parent directory, guaranteed
    /// to live on the exact same filesystem as `destinationPath` for atomic swap/rename and capped at 255 UTF-8 bytes.
    static func stagingPath(for destinationPath: String, token: String = shortToken()) -> String {
        let parent = (destinationPath as NSString).deletingLastPathComponent
        let originalName = (destinationPath as NSString).lastPathComponent
        let cleanToken = token.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let effectiveToken = cleanToken.isEmpty ? shortToken() : String(cleanToken.prefix(32))
        let suffix = "\(tempMarker)\(effectiveToken)"
        let maxStemBytes = max(1, maxFileNameUTF8Bytes - 1 - suffix.utf8.count)

        var trimmedName = originalName.isEmpty ? "item" : originalName
        if trimmedName.utf8.count > maxStemBytes {
            var built = ""
            built.reserveCapacity(maxStemBytes)
            for ch in trimmedName {
                let chBytes = String(ch).utf8.count
                if built.utf8.count + chBytes > maxStemBytes { break }
                built.append(ch)
            }
            trimmedName = built.isEmpty ? "item" : built
        }

        let fileName = ".\(trimmedName)\(suffix)"
        return (parent as NSString).appendingPathComponent(fileName)
    }

    /// Matches only hidden staging files produced by `stagingPath(for:token:)` (`.<name>.xfinder-tmp-<token>`),
    /// never user dotfiles such as `.gitignore`, `.zshrc`, or `.DS_Store`.
    static func isStagingFileName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name != ".", name != ".." else { return false }
        guard let markerRange = name.range(of: tempMarker, options: .backwards) else { return false }
        let stemStart = name.index(after: name.startIndex)
        guard markerRange.lowerBound > stemStart else { return false }
        let tokenPart = name[markerRange.upperBound...]
        guard !tokenPart.isEmpty else { return false }
        return tokenPart.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
    }

    static func orphanStagingPaths(in directory: String, entryNames: Set<String>) -> [String] {
        entryNames
            .filter { isStagingFileName($0) }
            .sorted()
            .map { (directory as NSString).appendingPathComponent($0) }
    }

    /// Extracts candidate directories where an interrupted job could have left `.xfinder-tmp-*` staging files.
    static func candidateOrphanDirectories(from entries: [JournalEntry]) -> [String] {
        struct Key: Hashable { let job: UUID; let source: String }
        var latest: [Key: JournalEntry] = [:]
        for entry in entries {
            latest[Key(job: entry.job, source: entry.source)] = entry
        }
        var dirs = Set<String>()
        for entry in latest.values where entry.phase != .done && entry.phase != .sourceRemoved {
            guard let destination = entry.destination, !destination.isEmpty else { continue }
            let standardized = (destination as NSString).standardizingPath
            dirs.insert(standardized)
            let parent = (standardized as NSString).deletingLastPathComponent
            if !parent.isEmpty {
                dirs.insert(parent)
            }
        }
        return dirs.sorted()
    }

    /// Scans `directories` with POSIX `readdir` (never missing `._*` or hidden staging entries) and removes any
    /// orphaned `.xfinder-tmp-*` files left behind by an interrupted job.
    @discardableResult
    static func removeOrphanStagingFiles(in directories: [String]) -> [String] {
        var removed: [String] = []
        for directory in Set(directories).sorted() {
            guard let names = directoryEntryNames(directory) else { continue }
            for orphan in orphanStagingPaths(in: directory, entryNames: names) {
                removePathQuietly(orphan)
                if !FileManager.default.fileExists(atPath: orphan) {
                    removed.append(orphan)
                }
            }
        }
        return removed
    }

    static func directoryEntryNames(_ directory: String) -> Set<String>? {
        guard let dir = opendir(directory) else { return nil }
        defer { closedir(dir) }
        var names = Set<String>()
        while let entry = readdir(dir) {
            let name: String = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                let bytes = raw.bindMemory(to: UInt8.self).prefix(Int(entry.pointee.d_namlen))
                return String(decoding: bytes, as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.insert(name)
            }
        }
        return names
    }

    // MARK: - Safe Atomic Replace

    enum StageResult: Equatable, Sendable {
        case success(bytes: Int64)
        case cancelled
        case failure(String)
    }

    enum AtomicReplaceResult: Equatable, Sendable {
        case replaced(bytes: Int64, swapped: Bool, trashedOldPath: String?)
        case cancelled
        case failed(String)
    }

    static func posixRenameSwap(_ from: String, _ to: String) -> Int32 {
        renamex_np(from, to, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }

    static func posixRename(_ from: String, _ to: String) -> Int32 {
        rename(from, to) == 0 ? 0 : errno
    }

    static func defaultTrashItem(_ path: String) -> String? {
        var resultingURL: NSURL?
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &resultingURL)
            return (resultingURL as URL?)?.path
        } catch {
            return nil
        }
    }

    static func removePathQuietly(_ path: String) {
        if unlink(path) == 0 || errno == ENOENT { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Executes an atomic file replacement without ever trashing or mutating `destinationPath` before the new file
    /// is completely written (and optionally verified):
    /// 1. Stages into hidden sibling `.<name>.xfinder-tmp-<token>` in `destinationPath`'s parent directory.
    /// 2. Optionally verifies staged bytes (e.g. SHA-256 on cross-volume move).
    /// 3. Atomically swaps `tmpPath` and `destinationPath` via `renamex_np(..., RENAME_SWAP)` and trashes `tmpPath`
    ///    (which now holds the old file, preserving Trash recovery). If `renamex_np` returns `ENOTSUP` / `EINVAL` /
    ///    `ENOTTY` / `ENOENT` (e.g. exFAT/SMB or vanished target), falls back cleanly to POSIX `rename(tmpPath, dstPath)`.
    /// 4. On cancellation or any error before swap, removes `tmpPath` so `destinationPath` stays 100% intact.
    static func executeAtomicReplace(
        destinationPath: String,
        token: String = shortToken(),
        stage: @Sendable (_ stagingPath: String) async -> StageResult,
        verify: (@Sendable (_ stagingPath: String) async -> Bool)? = nil,
        swap: @Sendable (_ stagingPath: String, _ destinationPath: String) -> Int32 = CopyPlanRules.posixRenameSwap,
        fallbackRename: @Sendable (_ stagingPath: String, _ destinationPath: String) -> Int32 = CopyPlanRules.posixRename,
        trashOld: @Sendable (_ oldFileAtStagingPath: String) -> String? = CopyPlanRules.defaultTrashItem,
        cleanupPath: @Sendable (_ path: String) -> Void = CopyPlanRules.removePathQuietly
    ) async -> AtomicReplaceResult {
        let tmpPath = stagingPath(for: destinationPath, token: token)
        cleanupPath(tmpPath)

        let staged = await stage(tmpPath)
        let copiedBytes: Int64
        switch staged {
        case .success(let bytes):
            copiedBytes = bytes
        case .cancelled:
            cleanupPath(tmpPath)
            return .cancelled
        case .failure(let detail):
            cleanupPath(tmpPath)
            return .failed(detail)
        }

        if let verify {
            let ok = await verify(tmpPath)
            guard ok else {
                cleanupPath(tmpPath)
                return .failed("hash mismatch")
            }
        }

        let swapErr = swap(tmpPath, destinationPath)
        if swapErr == 0 {
            let trashed = trashOld(tmpPath)
            if trashed == nil {
                cleanupPath(tmpPath)
            }
            return .replaced(bytes: copiedBytes, swapped: true, trashedOldPath: trashed)
        }

        if swapErr == ENOTSUP || swapErr == EINVAL || swapErr == ENOTTY || swapErr == ENOENT {
            let renameErr = fallbackRename(tmpPath, destinationPath)
            if renameErr == 0 {
                return .replaced(bytes: copiedBytes, swapped: false, trashedOldPath: nil)
            }
            cleanupPath(tmpPath)
            return .failed("rename errno \(renameErr)")
        }

        cleanupPath(tmpPath)
        return .failed("renamex_np errno \(swapErr)")
    }

    // MARK: - Cross-volume tree expansion

    struct TreeExpandError: Error, Equatable, Sendable {
        var errnoCode: Int32
    }

    struct ExpandedTree: Equatable, Sendable {
        struct Pair: Equatable, Sendable {
            var sourcePath: String
            var destinationPath: String
        }

        struct UnreadableItem: Equatable, Sendable {
            var path: String
            var errnoCode: Int32
        }

        var directories: [Pair] = []
        var symlinks: [Pair] = []
        var files: [TransferItem] = []
        var totalBytes: Int64 = 0
        var unreadablePaths: [UnreadableItem] = []
        var cancelled: Bool = false
    }

    /// Walks `source` physically (`FTS_PHYSICAL | FTS_NOCHDIR`, seeing `._*` AppleDouble files and never following
    /// symlinks) to produce a flat cross-volume copy plan rooted at `destination`.
    static func expandCrossVolumeTree(
        source: String,
        destination: String,
        isCancelled: () -> Bool = { false }
    ) -> Result<ExpandedTree, TreeExpandError> {
        var st = stat()
        guard lstat(source, &st) == 0 else {
            return .failure(TreeExpandError(errnoCode: errno))
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return .success(ExpandedTree(symlinks: [.init(sourcePath: source, destinationPath: destination)]))
        }
        if fileType != S_IFDIR {
            let size = Int64(st.st_size)
            let item = TransferItem(
                sourcePath: source,
                destinationPath: destination,
                size: size,
                parentDir: (destination as NSString).deletingLastPathComponent,
                rootSource: source
            )
            return .success(ExpandedTree(files: [item], totalBytes: size))
        }

        let cleanSource = source.hasSuffix("/") && source.count > 1 ? String(source.dropLast()) : source
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(cleanSource), nil]
        defer { free(argv[0]) }
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
            return .failure(TreeExpandError(errnoCode: errno))
        }
        defer { fts_close(fts) }

        var tree = ExpandedTree()
        while let ent = fts_read(fts) {
            if isCancelled() {
                tree.cancelled = true
                return .success(tree)
            }
            let info = Int32(ent.pointee.fts_info)
            if info == FTS_DP { continue }
            guard let cpath = ent.pointee.fts_path else { continue }
            let srcPath = String(cString: cpath)
            let dstPath: String
            if ent.pointee.fts_level == 0 || srcPath == cleanSource {
                dstPath = destination
            } else if srcPath.hasPrefix(cleanSource + "/") {
                let rel = String(srcPath.dropFirst(cleanSource.count + 1))
                dstPath = (destination as NSString).appendingPathComponent(rel)
            } else {
                let rel = (srcPath as NSString).lastPathComponent
                dstPath = (destination as NSString).appendingPathComponent(rel)
            }

            switch info {
            case FTS_D:
                tree.directories.append(.init(sourcePath: srcPath, destinationPath: dstPath))
            case FTS_F:
                let size = Int64(ent.pointee.fts_statp?.pointee.st_size ?? 0)
                tree.totalBytes += size
                tree.files.append(
                    TransferItem(
                        sourcePath: srcPath,
                        destinationPath: dstPath,
                        size: size,
                        parentDir: (dstPath as NSString).deletingLastPathComponent,
                        rootSource: source
                    )
                )
            case FTS_SL, FTS_SLNONE:
                tree.symlinks.append(.init(sourcePath: srcPath, destinationPath: dstPath))
            case FTS_DNR, FTS_ERR, FTS_NS:
                tree.unreadablePaths.append(.init(path: srcPath, errnoCode: ent.pointee.fts_errno))
            default:
                break
            }
        }
        return .success(tree)
    }
}
