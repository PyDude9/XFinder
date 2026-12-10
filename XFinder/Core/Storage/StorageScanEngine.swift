import Foundation
import Darwin

/// Scans one user-selected folder off the main actor. `FileWalk` is used so
/// the scan sees AppleDouble files that Foundation's directory enumerator can
/// hide, never follows symlinks, and preserves XFinder's measured traversal
/// behavior. Results retain bounded top-file metadata and a bounded chart hierarchy.
enum StorageScanEngine {
    static func scan(
        rootURL: URL,
        onProgress: @escaping @Sendable (StorageScanProgress) -> Void
    ) async -> StorageScanResult {
        let worker = Task.detached(priority: .utility) {
            scanSynchronously(rootURL: rootURL, onProgress: onProgress)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func scanSynchronously(
        rootURL: URL,
        onProgress: @Sendable (StorageScanProgress) -> Void
    ) -> StorageScanResult {
        let root = rootURL.standardizedFileURL
        let startedAccess = root.startAccessingSecurityScopedResource()
        defer {
            if startedAccess { root.stopAccessingSecurityScopedResource() }
        }

        var rootStat = stat()
        guard lstat(root.path, &rootStat) == 0 else {
            return StorageScanAccumulator().result(status: .failed, failure: .unavailableRoot)
        }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return StorageScanAccumulator().result(status: .failed, failure: .rootIsNotDirectory)
        }
        guard !isCloudOnly(root, stat: rootStat) else {
            return StorageScanAccumulator().result(status: .failed, failure: .rootCloudOnly)
        }

        guard access(root.path, R_OK | X_OK) == 0 else {
            return StorageScanAccumulator().result(status: .failed, failure: .rootNotReadable)
        }

        #if !SWIFT_PACKAGE
        return scanWithRustSession(root: root, rootStat: rootStat, onProgress: onProgress)
        #else
        var accumulator = StorageScanAccumulator()
        var tree = StorageTreeBuilder(name: root.lastPathComponent)
        var currentPath = ""
        var lastPublishedAt: TimeInterval = 0

        let walk = FileWalk.walk(
            root,
            limit: Int.max,
            isCancelled: { Task.isCancelled },
            onOther: { accumulator.skipEntry(); tree.recordSkippedEntry() },
            // A link is deliberately not followed; that is not a gap, so it must not make the result "partial".
            onLink: { accumulator.visitEntry() }
        ) { url, isDirectory, byteSize in
            guard !Task.isCancelled else { return .skip }
            currentPath = relativePath(of: url, under: root)

            var itemStat = stat()
            guard lstat(url.path, &itemStat) == 0 else {
                accumulator.skipEntry()
                tree.recordSkippedEntry()
                return isDirectory ? .skip : .descend
            }

            if isDirectory {
                tree.directory(currentPath, skipped: itemStat.st_dev != rootStat.st_dev || isCloudOnly(url, stat: itemStat))
                accumulator.visitEntry()
                // FileWalk does not descend through mount points. Count that
                // boundary as skipped so the UI labels the result partial.
                if itemStat.st_dev != rootStat.st_dev {
                    accumulator.markSkippedCurrentEntry()
                    return .skip
                }
                if isCloudOnly(url, stat: itemStat) {
                    accumulator.markSkippedCurrentEntry()
                    return .skip
                }
            } else if isCloudOnly(url, stat: itemStat) {
                accumulator.skipEntry()
                tree.recordSkippedEntry()
            } else {
                let previousCount = accumulator.fileCount
                accumulator.include(StorageScanFile(
                    name: url.lastPathComponent,
                    relativePath: currentPath,
                    logicalSize: byteSize
                ), hardLink: itemStat.st_nlink > 1
                    ? .init(device: UInt64(UInt32(bitPattern: itemStat.st_dev)), inode: UInt64(itemStat.st_ino)) : nil)
                if accumulator.fileCount > previousCount {
                    tree.file(.init(name: url.lastPathComponent, relativePath: currentPath, logicalSize: byteSize))
                }
            }

            if accumulator.visitedEntries.isMultiple(of: 128) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastPublishedAt >= 0.2 {
                    lastPublishedAt = now
                    onProgress(progress(from: accumulator, path: currentPath))
                }
            }
            return .descend
        }

        if Task.isCancelled || walk.cancelled {
            onProgress(progress(from: accumulator, path: currentPath))
            return accumulator.result(status: .cancelled)
        }
        if walk.truncated { accumulator.markSkippedCurrentEntry() }

        // The root can disappear or lose access after the initial permission
        // check. Do not present a zero-entry result as a successful empty scan.
        if access(root.path, R_OK | X_OK) != 0 {
            accumulator.markSkippedCurrentEntry()
        }

        onProgress(progress(from: accumulator, path: currentPath))
        var result = accumulator.result(status: .completed)
        result.tree = tree.finish()
        return result
        #endif
    }

    #if !SWIFT_PACKAGE
    private static func scanWithRustSession(
        root: URL,
        rootStat: stat,
        onProgress: @Sendable (StorageScanProgress) -> Void
    ) -> StorageScanResult {
        var rootName = root.lastPathComponent
        let session: OpaquePointer = rootName.withUTF8 { nBuf in
            xf_storage_session_new(
                nBuf.baseAddress,
                nBuf.count,
                StorageTreeBuilder.nodeLimit,
                StorageScanRules.largestFileLimit
            )
        }
        defer { xf_storage_session_free(session) }

        var currentPath = ""
        var lastPublishedAt: TimeInterval = 0
        var localCounter = 0

        func currentProgress() -> StorageScanProgress {
            var vis: Int = 0
            var files: Int = 0
            var skip: Int = 0
            xf_storage_session_counters(session, &vis, &files, &skip)
            return StorageScanProgress(
                visitedEntries: vis,
                fileCount: files,
                skippedCount: skip,
                currentRelativePath: currentPath
            )
        }

        let walk = FileWalk.walk(
            root,
            limit: Int.max,
            isCancelled: { Task.isCancelled },
            onOther: { xf_storage_session_skip_with_tree(session) },
            onLink: { xf_storage_session_visit_only(session) }
        ) { url, isDirectory, byteSize in
            guard !Task.isCancelled else { return .skip }
            currentPath = relativePath(of: url, under: root)

            var itemStat = stat()
            guard lstat(url.path, &itemStat) == 0 else {
                xf_storage_session_skip_with_tree(session)
                return isDirectory ? .skip : .descend
            }

            if isDirectory {
                let crossDev = itemStat.st_dev != rootStat.st_dev
                let cloud = isCloudOnly(url, stat: itemStat)
                var rel = currentPath
                rel.withUTF8 { rBuf in
                    xf_storage_session_add_dir(session, rBuf.baseAddress, rBuf.count, crossDev || cloud)
                }
                xf_storage_session_visit_only(session)
                if crossDev || cloud {
                    xf_storage_session_mark_skipped_current(session)
                    return .skip
                }
            } else if isCloudOnly(url, stat: itemStat) {
                xf_storage_session_skip_with_tree(session)
            } else {
                var fileName = url.lastPathComponent
                var rel = currentPath
                let hasHL = itemStat.st_nlink > 1
                let dev = UInt64(UInt32(bitPattern: itemStat.st_dev))
                let ino = UInt64(itemStat.st_ino)
                fileName.withUTF8 { nBuf in
                    rel.withUTF8 { rBuf in
                        xf_storage_session_add_file(
                            session,
                            nBuf.baseAddress, nBuf.count,
                            rBuf.baseAddress, rBuf.count,
                            byteSize,
                            hasHL, dev, ino
                        )
                    }
                }
            }

            localCounter &+= 1
            if localCounter & 127 == 0 {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastPublishedAt >= 0.2 {
                    lastPublishedAt = now
                    onProgress(currentProgress())
                }
            }
            return .descend
        }

        if Task.isCancelled || walk.cancelled {
            let p = currentProgress()
            onProgress(p)
            var packed = XfByteBuf(ptr: nil, len: 0, cap: 0)
            if xf_storage_session_finish(session, &packed) {
                defer { xf_buf_free(packed) }
                if let res = unpackRustSnapshot(packed, requestedStatus: .cancelled, includeTree: false) {
                    return res
                }
            }
            return StorageScanResult(
                status: .cancelled, failure: nil,
                visitedEntries: p.visitedEntries, fileCount: p.fileCount, skippedCount: p.skippedCount,
                logicalBytes: 0, didOverflow: false, largestFiles: []
            )
        }

        if walk.truncated { xf_storage_session_mark_skipped_current(session) }
        if access(root.path, R_OK | X_OK) != 0 {
            xf_storage_session_mark_skipped_current(session)
        }

        onProgress(currentProgress())
        var packed = XfByteBuf(ptr: nil, len: 0, cap: 0)
        guard xf_storage_session_finish(session, &packed) else {
            return StorageScanAccumulator().result(status: .failed, failure: .unavailableRoot)
        }
        defer { xf_buf_free(packed) }
        return unpackRustSnapshot(packed, requestedStatus: .completed, includeTree: true)
            ?? StorageScanAccumulator().result(status: .failed, failure: .unavailableRoot)
    }

    private static func unpackRustSnapshot(
        _ buf: XfByteBuf,
        requestedStatus: StorageScanStatus,
        includeTree: Bool
    ) -> StorageScanResult? {
        guard let base = buf.ptr, buf.len >= 42 else { return nil }
        let data = UnsafeBufferPointer(start: base, count: buf.len)

        func u32(_ off: Int) -> UInt32 {
            UInt32(data[off])
                | (UInt32(data[off + 1]) << 8)
                | (UInt32(data[off + 2]) << 16)
                | (UInt32(data[off + 3]) << 24)
        }
        func u64(_ off: Int) -> UInt64 {
            UInt64(u32(off)) | (UInt64(u32(off + 4)) << 32)
        }

        let visited = Int(min(u64(0), UInt64(Int.max)))
        let files = Int(min(u64(8), UInt64(Int.max)))
        let skipped = Int(min(u64(16), UInt64(Int.max)))
        let logicalBytes = Int64(bitPattern: u64(24))
        let didOverflow = data[32] != 0
        let simplified = data[33] != 0
        let largestCount = Int(u32(34))
        let nodeCount = Int(u32(38))

        var pos = 42
        var largest: [StorageScanFile] = []
        largest.reserveCapacity(largestCount)
        for _ in 0..<largestCount {
            guard pos + 12 <= data.count else { return nil }
            let lsize = Int64(bitPattern: u64(pos))
            let nlen = Int(u32(pos + 8))
            pos += 12
            guard pos + nlen + 4 <= data.count else { return nil }
            let name = String(decoding: data[pos..<(pos + nlen)], as: UTF8.self)
            pos += nlen
            let plen = Int(u32(pos))
            pos += 4
            guard pos + plen <= data.count else { return nil }
            let rel = String(decoding: data[pos..<(pos + plen)], as: UTF8.self)
            pos += plen
            largest.append(StorageScanFile(name: name, relativePath: rel, logicalSize: lsize))
        }

        var tree: StorageTree? = nil
        if includeTree {
            var nodes: [StorageTreeNode] = []
            nodes.reserveCapacity(nodeCount)
            for idx in 0..<nodeCount {
                guard pos + 29 <= data.count else { return nil }
                let parentRaw = Int64(bitPattern: u64(pos))
                let flags = data[pos + 8]
                let nbytes = Int64(bitPattern: u64(pos + 9))
                let nfcount = Int(min(u64(pos + 17), UInt64(Int.max)))
                let nlen = Int(u32(pos + 25))
                pos += 29
                guard pos + nlen + 4 <= data.count else { return nil }
                let name = String(decoding: data[pos..<(pos + nlen)], as: UTF8.self)
                pos += nlen
                let plen = Int(u32(pos))
                pos += 4
                guard pos + plen + 4 <= data.count else { return nil }
                let path = String(decoding: data[pos..<(pos + plen)], as: UTF8.self)
                pos += plen
                let ccount = Int(u32(pos))
                pos += 4
                guard pos + ccount * 4 <= data.count else { return nil }
                var children: [Int] = []
                children.reserveCapacity(ccount)
                for _ in 0..<ccount {
                    children.append(Int(u32(pos)))
                    pos += 4
                }
                nodes.append(StorageTreeNode(
                    id: idx,
                    name: name,
                    path: path,
                    parent: parentRaw < 0 ? nil : Int(parentRaw),
                    isDirectory: (flags & 1) != 0,
                    isAggregate: (flags & 2) != 0,
                    bytes: nbytes,
                    fileCount: nfcount,
                    skipped: (flags & 4) != 0,
                    children: children
                ))
            }
            tree = StorageTree(nodes: nodes, simplified: simplified)
        }

        let finalStatus: StorageScanStatus = (requestedStatus == .completed && (skipped > 0 || didOverflow))
            ? .partial
            : requestedStatus

        return StorageScanResult(
            status: finalStatus,
            failure: nil,
            visitedEntries: visited,
            fileCount: files,
            skippedCount: skipped,
            logicalBytes: logicalBytes,
            didOverflow: didOverflow,
            largestFiles: largest,
            tree: tree
        )
    }
    #endif

    private static func progress(from accumulator: StorageScanAccumulator, path: String) -> StorageScanProgress {
        StorageScanProgress(
            visitedEntries: accumulator.visitedEntries,
            fileCount: accumulator.fileCount,
            skippedCount: accumulator.skippedCount,
            currentRelativePath: path
        )
    }

    private static func relativePath(of url: URL, under root: URL) -> String {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(url.path.dropFirst(rootPath.count))
    }

    /// `SF_DATALESS` alone. Measured 2026-11-06: on 2 340 iCloud Drive entries it matched
    /// `ubiquitousItemDownloadingStatus == .notDownloaded` for all 1 932 cloud-only files (0 disagreements), while the
    /// per-entry `resourceValues` lookup made the scan 6–8× slower on local folders and 23× slower on iCloud Drive.
    private static func isCloudOnly(_ url: URL, stat info: stat) -> Bool {
        info.st_flags & UInt32(SF_DATALESS) != 0
    }
}
