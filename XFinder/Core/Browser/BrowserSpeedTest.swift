import Foundation
import Darwin

/// XF-T42-W5d — Built-in Browser Speed Test.
/// Runs repeatable filesystem and in-memory benchmarks inside an isolated temporary directory
/// (`NSTemporaryDirectory()/xfinder-speedtest-<uuid>`) and guarantees cleanup via `defer` even on cancel or error.
enum BrowserSpeedTest {

    enum StepKind: String, Sendable, Equatable, CaseIterable, Identifiable {
        case listDirectory
        case filterAndSort
        case copyAcrossSubfolders
        case filenameIndexQuery

        var id: String { rawValue }
    }

    struct Configuration: Sendable, Equatable {
        var listFileCount: Int
        var listPasses: Int
        var inMemoryEntryCount: Int
        var copyFileCount: Int
        var copySubfolderCount: Int
        var copyFileSizeBytes: Int

        static let standard = Configuration(
            listFileCount: 10_000,
            listPasses: 3,
            inMemoryEntryCount: 100_000,
            copyFileCount: 1_000,
            copySubfolderCount: 20,
            copyFileSizeBytes: 512
        )
    }

    enum IndexProbeResult: Sendable, Equatable {
        case notActive
        case measured(queryCount: Int, totalDurationMs: Double)
    }

    struct StepResult: Sendable, Equatable, Identifiable {
        var id: StepKind { kind }
        let kind: StepKind
        let itemCount: Int
        let durationMs: Double?
        let itemsPerSecond: Double?
        let megabytesPerSecond: Double?
        let isAvailable: Bool
    }

    struct Report: Sendable, Equatable {
        let generatedAt: Date
        let osVersion: String
        let configuration: Configuration
        let steps: [StepResult]
    }

    struct MarkdownLabels: Sendable, Equatable {
        let title: String
        let benchmarkColumn: String
        let itemsColumn: String
        let durationColumn: String
        let throughputColumn: String
        let listStepTitle: String
        let filterSortStepTitle: String
        let copyStepTitle: String
        let indexStepTitle: String
        let itemsPerSecSuffix: String
        let queriesPerSecSuffix: String
        let notAvailableLabel: String

        static let englishDefault = MarkdownLabels(
            title: "XFinder Browser Speed Test",
            benchmarkColumn: "Benchmark",
            itemsColumn: "Items",
            durationColumn: "Time (ms)",
            throughputColumn: "Throughput",
            listStepTitle: "List directory (getattrlistbulk)",
            filterSortStepTitle: "Filter + Sort in memory (EntryRules)",
            copyStepTitle: "Copy small files across subfolders",
            indexStepTitle: "FilenameIndex query latency",
            itemsPerSecSuffix: " items/s",
            queriesPerSecSuffix: " queries/s",
            notAvailableLabel: "N/A"
        )
    }

    enum SpeedTestError: Error, Equatable, Sendable {
        case cancelled
        case ioFailure(String, Int32)
        case injectedFailure
    }

    /// Runs the 4-step Browser benchmark off the main thread.
    /// The temporary directory `xfinder-speedtest-<uuid>` is ALWAYS removed in `defer` before this function returns.
    static func run(
        configuration: Configuration = .standard,
        baseTempDirectory: URL? = nil,
        indexProbe: (@Sendable () async -> IndexProbeResult)? = nil,
        onProgress: (@Sendable (StepKind) -> Void)? = nil,
        onTempDirectoryCreated: (@Sendable (URL) -> Void)? = nil,
        beforeStepHook: (@Sendable (StepKind, URL) throws -> Void)? = nil
    ) async throws -> Report {
        let worker = Task.detached(priority: .userInitiated) { () throws -> Report in
            let rootParent = baseTempDirectory ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            let tempRoot = rootParent.appendingPathComponent("xfinder-speedtest-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempRoot)
            }

            onTempDirectoryCreated?(tempRoot)
            try checkCancelled()

            var results: [StepResult] = []
            results.reserveCapacity(4)

            // 1. List N files via DirectoryReader.list (getattrlistbulk)
            onProgress?(.listDirectory)
            try beforeStepHook?(.listDirectory, tempRoot)
            let listResult = try benchmarkDirectoryList(in: tempRoot, config: configuration)
            results.append(listResult)

            // 2. Filter + Sort 100,000 in-memory entries via EntryRules
            onProgress?(.filterAndSort)
            try beforeStepHook?(.filterAndSort, tempRoot)
            let arrangeResult = try benchmarkFilterAndSort(config: configuration)
            results.append(arrangeResult)

            // 3. Copy 500–1,000 small files across subfolders
            onProgress?(.copyAcrossSubfolders)
            try beforeStepHook?(.copyAcrossSubfolders, tempRoot)
            let copyResult = try benchmarkCopyAcrossSubfolders(in: tempRoot, config: configuration)
            results.append(copyResult)

            // 4. FilenameIndex query latency (if index is active, else N/A)
            onProgress?(.filenameIndexQuery)
            try beforeStepHook?(.filenameIndexQuery, tempRoot)
            try checkCancelled()
            let indexOutcome: IndexProbeResult
            if let indexProbe {
                indexOutcome = await indexProbe()
            } else {
                indexOutcome = .notActive
            }
            try checkCancelled()

            switch indexOutcome {
            case .notActive:
                results.append(StepResult(
                    kind: .filenameIndexQuery,
                    itemCount: 0,
                    durationMs: nil,
                    itemsPerSecond: nil,
                    megabytesPerSecond: nil,
                    isAvailable: false
                ))
            case .measured(let queryCount, let totalMs):
                let count = max(1, queryCount)
                let perQueryMs = totalMs / Double(count)
                let qps = totalMs > 0 ? (Double(count) / (totalMs / 1_000.0)) : 0
                results.append(StepResult(
                    kind: .filenameIndexQuery,
                    itemCount: count,
                    durationMs: perQueryMs,
                    itemsPerSecond: qps,
                    megabytesPerSecond: nil,
                    isAvailable: true
                ))
            }

            return Report(
                generatedAt: Date(),
                osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                configuration: configuration,
                steps: results
            )
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: - Markdown formatting

    static func formatMarkdown(
        report: Report,
        labels: MarkdownLabels = .englishDefault
    ) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let timestamp = iso.string(from: report.generatedAt)

        var lines: [String] = []
        lines.append("### \(labels.title)")
        lines.append("- macOS: `\(report.osVersion)`")
        lines.append("- Timestamp: `\(timestamp)`")
        lines.append("")
        lines.append("| \(labels.benchmarkColumn) | \(labels.itemsColumn) | \(labels.durationColumn) | \(labels.throughputColumn) |")
        lines.append("|---|---:|---:|---:|")

        for step in report.steps {
            let name: String
            switch step.kind {
            case .listDirectory: name = labels.listStepTitle
            case .filterAndSort: name = labels.filterSortStepTitle
            case .copyAcrossSubfolders: name = labels.copyStepTitle
            case .filenameIndexQuery: name = labels.indexStepTitle
            }

            guard step.isAvailable, let ms = step.durationMs, let rate = step.itemsPerSecond else {
                lines.append("| \(name) | — | \(labels.notAvailableLabel) | \(labels.notAvailableLabel) |")
                continue
            }

            let msString = String(format: "%.2f ms", ms)
            let rateNumber = Int(rate.rounded()).formatted(.number)
            let suffix = step.kind == .filenameIndexQuery ? labels.queriesPerSecSuffix : labels.itemsPerSecSuffix
            var throughput = "\(rateNumber)\(suffix)"
            if let mbps = step.megabytesPerSecond, mbps > 0 {
                throughput += String(format: " (%.1f MB/s)", mbps)
            }
            lines.append("| \(name) | \(step.itemCount.formatted(.number)) | \(msString) | \(throughput) |")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Individual Benchmarks

    private static func benchmarkDirectoryList(
        in tempRoot: URL,
        config: Configuration
    ) throws -> StepResult {
        let listDir = tempRoot.appendingPathComponent("list-bench", isDirectory: true)
        try FileManager.default.createDirectory(at: listDir, withIntermediateDirectories: true)

        let count = max(1, config.listFileCount)
        let dirPath = listDir.path
        for i in 0..<count {
            if i.isMultiple(of: 256) { try checkCancelled() }
            let filePath = "\(dirPath)/item_\(i).dat"
            let fd = filePath.withCString { open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
            if fd < 0 {
                throw SpeedTestError.ioFailure("open(create)", errno)
            }
            close(fd)
        }

        let passes = max(1, config.listPasses)
        var durationsMs: [Double] = []
        durationsMs.reserveCapacity(passes)

        for _ in 0..<passes {
            try checkCancelled()
            let t0 = DispatchTime.now().uptimeNanoseconds
            let outcome = DirectoryReader.list(dirPath)
            let t1 = DispatchTime.now().uptimeNanoseconds
            switch outcome {
            case .success(let entries):
                guard entries.count == count else {
                    throw SpeedTestError.ioFailure("DirectoryReader.list count mismatch", 0)
                }
            case .failure(let err):
                throw SpeedTestError.ioFailure("DirectoryReader.list(\(err))", 0)
            }
            durationsMs.append(Double(t1 &- t0) / 1_000_000.0)
        }

        durationsMs.sort()
        let medianMs = durationsMs[durationsMs.count / 2]
        let seconds = max(medianMs / 1_000.0, 1e-9)
        return StepResult(
            kind: .listDirectory,
            itemCount: count,
            durationMs: medianMs,
            itemsPerSecond: Double(count) / seconds,
            megabytesPerSecond: nil,
            isAvailable: true
        )
    }

    private static func benchmarkFilterAndSort(
        config: Configuration
    ) throws -> StepResult {
        let count = max(1, config.inMemoryEntryCount)
        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(count)

        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)
        let prefixes = [
            "B\u{00E1}o c\u{00E1}o t\u{00E0}i ch\u{00ED}nh_",
            "T\u{00E0}i li\u{1EC7}u thi\u{1EBF}t k\u{1EBF}_",
            "\u{1EA2}nh ch\u{1EE5}p m\u{00E0}n h\u{00EC}nh_",
            "D\u{1EF1} \u{00E1}n XFinder_",
            "archive_bundle_",
        ]
        let extensions = ["pdf", "docx", "png", "swift", "zip"]

        for i in 0..<count {
            if i.isMultiple(of: 4_096) { try checkCancelled() }
            let isFolder = (i % 16 == 0)
            let isHidden = (i % 64 == 0)
            let p = prefixes[i % prefixes.count]
            let ext = extensions[i % extensions.count]
            let rawName = isFolder ? "\(p)\(i)" : "\(p)\(i).\(ext)"
            let name = isHidden ? ".\(rawName)" : rawName
            let entry = DirectoryEntry(
                name: name,
                path: "/tmp/bench/\(name)",
                kind: isFolder ? .directory : .file,
                isPackage: false,
                isHidden: isHidden,
                size: isFolder ? -1 : Int64((i * 131) % 1_048_576),
                modified: baseDate.addingTimeInterval(Double(i % 86_400)),
                created: baseDate,
                volumeID: 1
            )
            entries.append(entry)
        }

        try checkCancelled()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let visible = EntryRules.visible(entries, showHidden: false)
        let filtered = EntryRules.filter(visible, query: "bao cao")
        let sorted = EntryRules.sorted(
            visible,
            by: SortOrder(key: .name, ascending: true),
            foldersFirst: true,
            kindName: { $0.isFolderLike ? "folder" : $0.ext }
        )
        let t1 = DispatchTime.now().uptimeNanoseconds

        precondition(!sorted.isEmpty && filtered.count <= visible.count)

        let durationMs = Double(t1 &- t0) / 1_000_000.0
        let seconds = max(durationMs / 1_000.0, 1e-9)
        return StepResult(
            kind: .filterAndSort,
            itemCount: count,
            durationMs: durationMs,
            itemsPerSecond: Double(count) / seconds,
            megabytesPerSecond: nil,
            isAvailable: true
        )
    }

    private static func benchmarkCopyAcrossSubfolders(
        in tempRoot: URL,
        config: Configuration
    ) throws -> StepResult {
        let srcRoot = tempRoot.appendingPathComponent("copy-src", isDirectory: true)
        let dstRoot = tempRoot.appendingPathComponent("copy-dst", isDirectory: true)
        let folderCount = max(1, config.copySubfolderCount)
        let fileCount = max(1, config.copyFileCount)
        let payloadSize = max(1, config.copyFileSizeBytes)

        var srcDirs: [URL] = []
        var dstDirs: [URL] = []
        srcDirs.reserveCapacity(folderCount)
        dstDirs.reserveCapacity(folderCount)

        for f in 0..<folderCount {
            let subName = String(format: "sub_%02d", f)
            let s = srcRoot.appendingPathComponent(subName, isDirectory: true)
            let d = dstRoot.appendingPathComponent(subName, isDirectory: true)
            try FileManager.default.createDirectory(at: s, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            srcDirs.append(s)
            dstDirs.append(d)
        }

        let payload = [UInt8](repeating: 0x5A, count: payloadSize)
        var copyPairs: [(src: String, dst: String)] = []
        copyPairs.reserveCapacity(fileCount)

        for i in 0..<fileCount {
            if i.isMultiple(of: 128) { try checkCancelled() }
            let bucket = i % folderCount
            let fileName = "small_\(i).bin"
            let sPath = srcDirs[bucket].appendingPathComponent(fileName).path
            let dPath = dstDirs[bucket].appendingPathComponent(fileName).path
            let fd = sPath.withCString { open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
            if fd < 0 {
                throw SpeedTestError.ioFailure("open(copy-src)", errno)
            }
            let written = payload.withUnsafeBytes { ptr in
                write(fd, ptr.baseAddress, payloadSize)
            }
            close(fd)
            if written != payloadSize {
                throw SpeedTestError.ioFailure("write(copy-src)", errno)
            }
            copyPairs.append((sPath, dPath))
        }

        try checkCancelled()
        let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL)
        let t0 = DispatchTime.now().uptimeNanoseconds
        for (idx, pair) in copyPairs.enumerated() {
            if idx.isMultiple(of: 64) { try checkCancelled() }
            let rc = pair.src.withCString { sPtr in
                pair.dst.withCString { dPtr in
                    copyfile(sPtr, dPtr, nil, flags)
                }
            }
            if rc != 0 {
                throw SpeedTestError.ioFailure("copyfile", errno)
            }
        }
        let t1 = DispatchTime.now().uptimeNanoseconds

        let durationMs = Double(t1 &- t0) / 1_000_000.0
        let seconds = max(durationMs / 1_000.0, 1e-9)
        let totalMB = Double(fileCount * payloadSize) / (1024.0 * 1024.0)
        return StepResult(
            kind: .copyAcrossSubfolders,
            itemCount: fileCount,
            durationMs: durationMs,
            itemsPerSecond: Double(fileCount) / seconds,
            megabytesPerSecond: totalMB / seconds,
            isAvailable: true
        )
    }

    private static func checkCancelled() throws {
        if Task.isCancelled {
            throw SpeedTestError.cancelled
        }
    }
}
