import XCTest
import Foundation

final class ArchiveTreeRulesTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("xf-w5a-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @discardableResult
    private func runTool(_ executable: String, _ arguments: [String], in directory: URL? = nil) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let directory { proc.currentDirectoryURL = directory }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return -1 }
        proc.waitUntilExit()
        return proc.terminationStatus
    }

    private func makeZipFixture(_ files: [String: String], name: String = "sample.zip") throws -> URL {
        let src = tempRoot.appendingPathComponent("src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for (rel, body) in files {
            let fileURL = src.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        let out = tempRoot.appendingPathComponent(name)
        XCTAssertEqual(runTool("/usr/bin/zip", ["-qr", out.path, "."], in: src), 0)
        return out
    }

    private func makeDotTarGzFixture(_ files: [String: String], name: String = "dot.tar.gz") throws -> URL {
        let src = tempRoot.appendingPathComponent("tar-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for (rel, body) in files {
            let fileURL = src.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        let out = tempRoot.appendingPathComponent(name)
        XCTAssertEqual(runTool("/usr/bin/tar", ["-czf", out.path, "-C", src.path, "."]), 0)
        return out
    }

    // MARK: - Supported Extensions

    func testBrowsableArchiveExtensionsAndExclusions() {
        for valid in [
            "/Users/me/Downloads/Photos.zip",
            "/Users/me/Downloads/Photos.ZIP",
            "/Users/me/archive.tar",
            "/Users/me/archive.tar.gz",
            "/Users/me/archive.tgz",
            "/Users/me/archive.tar.bz2",
            "/Users/me/archive.tbz2",
            "/Users/me/archive.tar.xz",
            "/Users/me/archive.txz",
            "/Users/me/archive.tar.zst",
            "/Users/me/archive.7z",
            "/Users/me/archive.cpio",
            "/Users/me/image.iso",
        ] {
            XCTAssertTrue(ArchiveTreeRules.isBrowsableArchive(path: valid), "expected browsable: \(valid)")
        }

        // Directories, bundles/packages, and user document formats must never be hijacked.
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Users/me/Folder.zip", isDirectory: true))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Applications/Safari.app", isDirectory: true, isPackage: true))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Applications/Safari.app", isDirectory: false, isPackage: true))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Users/me/Report.docx"))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Users/me/Slides.key"))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Users/me/Book.epub"))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Users/me/.zip"))
        XCTAssertFalse(ArchiveTreeRules.isBrowsableArchive(path: "/Users/me/.tar.gz"))
    }

    // MARK: - PaneLocation Encode / Decode & Join Agreement

    func testEncodeDecodeRoundTripIncludingSpecialCharacters() {
        let cases: [PaneLocation] = [
            .disk("/Users/me/Documents"),
            .archive(archivePath: "/Users/me/Downloads/Photos.zip", innerPath: ""),
            .archive(archivePath: "/Users/me/Downloads/Photos.zip", innerPath: "2026/Summer"),
            .archive(archivePath: "/Users/me/Tải về/Ảnh đẹp (1).tar.gz", innerPath: "Mùa hè/biển [1].jpg"),
            .archive(archivePath: "/Users/me/Wow! 100%/ literal%21test!.zip", innerPath: "bang!/inside!.txt"),
        ]

        for loc in cases {
            let encoded = ArchiveTreeRules.encodeLocation(loc)
            let decoded = ArchiveTreeRules.decodeLocation(encoded)
            XCTAssertEqual(decoded, loc, "failed round-trip for \(loc) -> \(encoded)")
        }

        // Window/tab title relies on `(encoded as NSString).lastPathComponent` being human-readable.
        let rootEncoded = ArchiveTreeRules.encodeLocation(.archive(archivePath: "/Users/me/Tải về/Ảnh đẹp.zip", innerPath: ""))
        XCTAssertEqual((rootEncoded as NSString).lastPathComponent, "Ảnh đẹp.zip")

        let subEncoded = ArchiveTreeRules.encodeLocation(.archive(archivePath: "/Users/me/Tải về/Ảnh đẹp.zip", innerPath: "2026/Mùa hè"))
        XCTAssertEqual((subEncoded as NSString).lastPathComponent, "Mùa hè")

        // `DirectoryEntry.joinPath(parent: virtualParentJoinPrefix, name: child)` must equal `encodeLocation`.
        for parentInner in ["", "2026", "2026/Mùa hè"] {
            let prefix = ArchiveTreeRules.virtualParentJoinPrefix(archivePath: "/Users/me/Wow!/a%b.zip", innerPath: parentInner)
            let joined = DirectoryEntry.joinPath(parent: prefix, name: "child.txt")
            let expectedInner = parentInner.isEmpty ? "child.txt" : parentInner + "/child.txt"
            let expected = ArchiveTreeRules.encodeLocation(.archive(archivePath: "/Users/me/Wow!/a%b.zip", innerPath: expectedInner))
            XCTAssertEqual(joined, expected)
            XCTAssertEqual(
                ArchiveTreeRules.decodeLocation(joined),
                .archive(archivePath: "/Users/me/Wow!/a%b.zip", innerPath: expectedInner)
            )
        }
    }

    func testDecodeRejectsTraversalAndMalformedVirtualPaths() {
        for hostile in [
            "xfinder-archive://",
            "xfinder-archive://relative/archive.zip",
            "xfinder-archive:///Users/me/../etc/archive.zip",
            "xfinder-archive:///Users/me/a.zip!/../evil.txt",
            "xfinder-archive:///Users/me/a.zip!/sub/../../evil.txt",
            "xfinder-archive:///Users/me/a.zip!//etc/passwd",
            "xfinder-archive:///Users/me/a.zip!/sub:colon",
            "xfinder-archive:///Users/me/a.zip!/sub\\backslash",
            "xfinder-archive:///Users/me/a.zip!/bad\u{0000}null",
            "xfinder-archive:///Users/me/a.zip!/bad\nnewline",
            "xfinder-archive:///Users/me/a%99bad.zip",
            "xfinder-virtual://recents",
        ] {
            XCTAssertNil(ArchiveTreeRules.decodeLocation(hostile), "expected nil for: \(hostile)")
        }
    }

    // MARK: - Implicit Folders, Drill-Down, Size/Mtime Roll-Up & Traversal Rejection

    func testVirtualChildrenSynthesizesImplicitFoldersAndAggregatesMetadata() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_500)
        let t3 = Date(timeIntervalSince1970: 1_700_000_900)

        // Flat TOC with NO explicit directory headers for `docs/`, `docs/api/`, or `src/`.
        let toc: [ArchiveTOCEntry] = [
            ArchiveTOCEntry(rawPath: "README.md", size: 120, modified: t1),
            ArchiveTOCEntry(rawPath: "docs/guide.md", size: 300, modified: t2),
            ArchiveTOCEntry(rawPath: "docs/api/v1/spec.json", size: 700, modified: t3),
            ArchiveTOCEntry(rawPath: "./src/main.swift", size: 250, modified: t2),
            ArchiveTOCEntry(rawPath: "./", size: 0, modified: t1, kind: .directory),
            ArchiveTOCEntry(rawPath: ".gitignore", size: 15, modified: t1),
        ]

        let rootNodes = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "")
        XCTAssertEqual(rootNodes.map(\.name), ["README.md", "docs", "src", ".gitignore"])

        let byName = Dictionary(uniqueKeysWithValues: rootNodes.map { ($0.name, $0) })
        XCTAssertEqual(byName["README.md"]?.isDirectory, false)
        XCTAssertEqual(byName["README.md"]?.size, 120)

        // `docs` was synthesized implicitly and aggregates 300 + 700 = 1000 bytes and latest mtime `t3`.
        XCTAssertEqual(byName["docs"]?.isDirectory, true)
        XCTAssertNil(byName["docs"]?.rawArchivePath)
        XCTAssertEqual(byName["docs"]?.size, 1_000)
        XCTAssertEqual(byName["docs"]?.modified, t3)

        XCTAssertEqual(byName["src"]?.isDirectory, true)
        XCTAssertEqual(byName["src"]?.size, 250)
        XCTAssertEqual(byName[".gitignore"]?.isHidden, true)

        // Drill down into `docs` -> `docs/api` -> `docs/api/v1`.
        let docsChildren = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "docs")
        XCTAssertEqual(docsChildren.map(\.name), ["guide.md", "api"])
        XCTAssertEqual(docsChildren.first(where: { $0.name == "api" })?.size, 700)

        let apiChildren = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "docs/api")
        XCTAssertEqual(apiChildren.map(\.innerPath), ["docs/api/v1"])

        let v1Children = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "docs/api/v1")
        XCTAssertEqual(v1Children.count, 1)
        XCTAssertEqual(v1Children.first?.name, "spec.json")
        XCTAssertEqual(v1Children.first?.size, 700)
    }

    func testVirtualChildrenFiltersUnsafeEntriesAndEscapingLinks() {
        let toc: [ArchiveTOCEntry] = [
            ArchiveTOCEntry(rawPath: "safe/hello.txt", size: 5),
            ArchiveTOCEntry(rawPath: "../evil.txt", size: 99),
            ArchiveTOCEntry(rawPath: "safe/../../outside.txt", size: 99),
            ArchiveTOCEntry(rawPath: "/etc/passwd", size: 99),
            ArchiveTOCEntry(rawPath: "//server/share/x", size: 99),
            ArchiveTOCEntry(rawPath: "win\\path.txt", size: 99),
            ArchiveTOCEntry(rawPath: "colon:name.txt", size: 99),
            ArchiveTOCEntry(rawPath: "ctrl\u{0007}.txt", size: 99),
            ArchiveTOCEntry(rawPath: "safe/bad-abs-link", size: 0, kind: .symlink, linkTarget: "/etc/hosts"),
            ArchiveTOCEntry(rawPath: "safe/bad-rel-link", size: 0, kind: .symlink, linkTarget: "../../outside"),
            ArchiveTOCEntry(rawPath: "safe/ok-rel-link", size: 0, kind: .symlink, linkTarget: "hello.txt"),
            ArchiveTOCEntry(rawPath: "fifo", size: 0, kind: .unsupported),
        ]

        let root = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "")
        XCTAssertEqual(root.map(\.name), ["safe"])

        let safeChildren = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "safe")
        XCTAssertEqual(safeChildren.map(\.name), ["hello.txt", "ok-rel-link"])
        XCTAssertEqual(safeChildren.first(where: { $0.name == "ok-rel-link" })?.isSymlink, true)

        // Querying an unsafe innerPath returns empty immediately.
        XCTAssertTrue(ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "../safe").isEmpty)
    }

    func testCaseInsensitiveFolderDeduplicationMatchesAPFS() {
        let toc: [ArchiveTOCEntry] = [
            ArchiveTOCEntry(rawPath: "Assets/logo.png", size: 100),
            ArchiveTOCEntry(rawPath: "assets/icon.png", size: 200),
        ]
        let root = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "")
        XCTAssertEqual(root.count, 1)
        XCTAssertEqual(root.first?.size, 300)

        let inside = ArchiveTreeRules.virtualChildren(entries: toc, atInnerPath: "Assets")
        XCTAssertEqual(inside.map(\.name), ["logo.png", "icon.png"])
    }

    // MARK: - Parent Navigation (Go Up) & Breadcrumbs

    func testParentNavigationWalksInnerFoldersThenExitsToEnclosingDiskFolder() {
        let archive = "/Users/me/Downloads/Bundle.tar.gz"
        let start = PaneLocation.archive(archivePath: archive, innerPath: "sub/dir")

        let step1 = ArchiveTreeRules.parentNavigation(from: start)
        XCTAssertEqual(step1?.destination, .archive(archivePath: archive, innerPath: "sub"))
        XCTAssertEqual(step1?.childToSelect, "dir")

        let step2 = ArchiveTreeRules.parentNavigation(from: step1!.destination)
        XCTAssertEqual(step2?.destination, .archive(archivePath: archive, innerPath: ""))
        XCTAssertEqual(step2?.childToSelect, "sub")

        let step3 = ArchiveTreeRules.parentNavigation(from: step2!.destination)
        XCTAssertEqual(step3?.destination, .disk("/Users/me/Downloads"))
        XCTAssertEqual(step3?.childToSelect, "Bundle.tar.gz")
    }

    func testLocationBarSegmentsAndTypedResolution() {
        let archive = "/Users/me/Downloads/Photos.zip"
        let segs = ArchiveTreeRules.locationBarSegments(
            archivePath: archive,
            innerPath: "2026/Summer",
            rootName: "Macintosh HD"
        )
        XCTAssertEqual(segs.map(\.name), ["Macintosh HD", "Users", "me", "Downloads", "Photos.zip", "2026", "Summer"])
        XCTAssertEqual(segs[3].path, "/Users/me/Downloads")
        XCTAssertEqual(segs[4].path, ArchiveTreeRules.encodeLocation(.archive(archivePath: archive, innerPath: "")))
        XCTAssertEqual(segs[5].path, ArchiveTreeRules.encodeLocation(.archive(archivePath: archive, innerPath: "2026")))
        XCTAssertEqual(segs[6].path, ArchiveTreeRules.encodeLocation(.archive(archivePath: archive, innerPath: "2026/Summer")))

        let current = segs[6].path
        // Relative step inside archive
        XCTAssertEqual(
            ArchiveTreeRules.resolveTypedLocation(typed: "../Winter", current: current, home: "/Users/me"),
            ArchiveTreeRules.encodeLocation(.archive(archivePath: archive, innerPath: "2026/Winter"))
        )
        // Climbing above archive root lands in the enclosing disk folder
        XCTAssertEqual(
            ArchiveTreeRules.resolveTypedLocation(typed: "../../..", current: current, home: "/Users/me"),
            "/Users/me/Downloads"
        )
    }

    // MARK: - Preview Cache Eviction Rules

    func testPreviewEvictionByCountAndByteHysteresis() {
        let records: [ArchiveTreeRules.PreviewCacheRecord] = [
            .init(key: "a", tick: 1, bytes: 40),
            .init(key: "b", tick: 2, bytes: 40),
            .init(key: "c", tick: 3, bytes: 40),
            .init(key: "d", tick: 4, bytes: 40),
        ]
        // Count cap = 2 -> oldest two ("a", "b") evicted.
        XCTAssertEqual(
            ArchiveTreeRules.previewEvictionVictims(records: records, maxFiles: 2, maxBytes: 10_000),
            ["a", "b"]
        )

        // Byte cap = 100 (target 90) over total 160 -> must evict "a" (40 -> 120) and "b" (40 -> 80 <= 90).
        XCTAssertEqual(
            ArchiveTreeRules.previewEvictionVictims(records: records, maxFiles: 64, maxBytes: 100),
            ["a", "b"]
        )
    }

    // MARK: - Real Archive Integration: Listing, Bracketed Single-File Extraction & Preview Cache Cleanup

    func testRealZipAndDotTarGzListingAndSingleEntryLazyExtraction() async throws {
        let zipURL = try makeZipFixture([
            "top.txt": "top-level-content",
            "nested/deep/file [1].txt": "bracket-payload-ok",
            "nested/tệp tiếng việt.md": "xin chào",
        ])

        let dotTarURL = try makeDotTarGzFixture([
            "alpha.txt": "alpha-data",
            "sub/beta [2].txt": "beta-dot-tar-ok",
            "sub/child/gamma.txt": "gamma-ok",
        ])

        let session = ArchiveBrowseSession(maxCachedArchives: 4, maxPreviewFiles: 2, maxPreviewBytes: 10 * 1024 * 1024)
        let scope = UUID()

        // 1. Listing root and nested folders of both `.zip` and `./`-prefixed `.tar.gz`.
        guard case .success(let zipRoot) = await session.listDirectory(archivePath: zipURL.path, innerPath: "") else {
            return XCTFail("expected zip root listing")
        }
        XCTAssertEqual(Set(zipRoot.map(\.name)), ["top.txt", "nested"])

        guard case .success(let tarSub) = await session.listDirectory(archivePath: dotTarURL.path, innerPath: "sub") else {
            return XCTFail("expected dot.tar.gz sub listing")
        }
        XCTAssertEqual(Set(tarSub.map(\.name)), ["beta [2].txt", "child"])

        // 2. Single-entry lazy extraction handles `fnmatch` glob characters (`[1]`, `[2]`) and `./`-prefixed tar paths.
        let extractedZipFile = tempRoot.appendingPathComponent("out-bracket.txt")
        _ = try await SystemArchiveReader.extractSingleEntry(
            archivePath: zipURL.path,
            entryPath: "nested/deep/file [1].txt",
            destinationURL: extractedZipFile
        )
        XCTAssertEqual(try String(contentsOf: extractedZipFile, encoding: .utf8), "bracket-payload-ok")

        let extractedTarFile = tempRoot.appendingPathComponent("out-beta.txt")
        _ = try await SystemArchiveReader.extractSingleEntry(
            archivePath: dotTarURL.path,
            entryPath: "sub/beta [2].txt",
            destinationURL: extractedTarFile
        )
        XCTAssertEqual(try String(contentsOf: extractedTarFile, encoding: .utf8), "beta-dot-tar-ok")

        // Extracting a directory subtree (drag-out of a folder from inside an archive) preserves children.
        let extractedSubtree = tempRoot.appendingPathComponent("out-sub-dir")
        _ = try await SystemArchiveReader.extractSingleEntry(
            archivePath: dotTarURL.path,
            entryPath: "sub",
            destinationURL: extractedSubtree,
            allowDirectory: true
        )
        XCTAssertEqual(
            try String(contentsOf: extractedSubtree.appendingPathComponent("child/gamma.txt"), encoding: .utf8),
            "gamma-ok"
        )

        // 3. Traversal and Quick Look directory-extraction refusals.
        let forbiddenDest = tempRoot.appendingPathComponent("should-not-exist.txt")
        do {
            _ = try await SystemArchiveReader.extractSingleEntry(
                archivePath: zipURL.path,
                entryPath: "../evil.txt",
                destinationURL: forbiddenDest
            )
            XCTFail("expected traversal refusal")
        } catch let error as SystemArchiveReader.SingleExtractError {
            XCTAssertEqual(error, .unsafeEntryPath("../evil.txt"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: forbiddenDest.path))

        do {
            _ = try await session.previewFileURL(archivePath: zipURL.path, innerPath: "nested", scope: scope)
            XCTFail("Quick Look preview must refuse extracting whole folders")
        } catch let error as SystemArchiveReader.SingleExtractError {
            XCTAssertEqual(error, .directoryNotAllowedForPreview("nested"))
        }

        // 4. Temp preview cache (`xfinder-archive-preview-<uuid>`), LRU cap = 2, and tab-close cleanup.
        let p1 = try await session.previewFileURL(archivePath: zipURL.path, innerPath: "top.txt", scope: scope)
        XCTAssertEqual(p1.lastPathComponent, "top.txt")
        XCTAssertEqual(try String(contentsOf: p1, encoding: .utf8), "top-level-content")

        // Second preview of same file returns identical cached temp URL without re-extracting.
        let p1Hit = try await session.previewFileURL(archivePath: zipURL.path, innerPath: "top.txt", scope: scope)
        XCTAssertEqual(p1, p1Hit)

        let p2 = try await session.previewFileURL(archivePath: zipURL.path, innerPath: "nested/tệp tiếng việt.md", scope: scope)
        XCTAssertEqual(try String(contentsOf: p2, encoding: .utf8), "xin chào")
        let countAfterTwo = await session.cachedPreviewCount(for: scope)
        XCTAssertEqual(countAfterTwo, 2)

        // Third distinct preview triggers LRU eviction (`maxPreviewFiles == 2`), removing `p1` from disk.
        let p3 = try await session.previewFileURL(archivePath: zipURL.path, innerPath: "nested/deep/file [1].txt", scope: scope)
        XCTAssertTrue(FileManager.default.fileExists(atPath: p3.path))
        let countAfterThree = await session.cachedPreviewCount(for: scope)
        XCTAssertEqual(countAfterThree, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: p1.path), "oldest preview file must be evicted on disk")

        let maybeRoot = await session.previewDirectoryURL(for: scope)
        let previewRootURL = try XCTUnwrap(maybeRoot)
        XCTAssertTrue(previewRootURL.lastPathComponent.hasPrefix("xfinder-archive-preview-"))
        XCTAssertTrue(ArchiveRunner.isPrivateDirectory(previewRootURL))

        // Tab close cleanup deletes the entire `xfinder-archive-preview-<scope>` directory.
        await session.cleanupPreviewScope(scope)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewRootURL.path))
        let countAfterCleanup = await session.cachedPreviewCount(for: scope)
        XCTAssertEqual(countAfterCleanup, 0)
    }

    func testTOCCacheInvalidatesWhenArchiveChangesOnDisk() async throws {
        let zipURL = try makeZipFixture(["v1.txt": "one"], name: "mutable.zip")
        let session = ArchiveBrowseSession()

        guard case .success(let first) = await session.listDirectory(archivePath: zipURL.path, innerPath: "") else {
            return XCTFail("expected v1 listing")
        }
        XCTAssertEqual(first.map(\.name), ["v1.txt"])

        // Replace the archive at the same path with different contents; `Identity` changes so cache must refresh.
        let replacement = try makeZipFixture(["v2-a.txt": "two", "v2-b.txt": "three"], name: "replacement.zip")
        try FileManager.default.removeItem(at: zipURL)
        try FileManager.default.moveItem(at: replacement, to: zipURL)

        guard case .success(let second) = await session.listDirectory(archivePath: zipURL.path, innerPath: "") else {
            return XCTFail("expected v2 listing")
        }
        XCTAssertEqual(Set(second.map(\.name)), ["v2-a.txt", "v2-b.txt"])
    }

    func testBareSpaceDoesNotTriggerTypeSelectUnlessPrefixIsActive() {
        var ts = EntryRules.TypeSelect()
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // Fresh state: Space must route to Quick Look (`!isActive`) instead of type-selecting row 0.
        XCTAssertFalse(ts.isActive(at: t0))

        // Mid-word typing ("my"): Space within 1.0s continues type-select ("my ").
        _ = ts.type("m", at: t0)
        _ = ts.type("y", at: t0.addingTimeInterval(0.2))
        XCTAssertTrue(ts.isActive(at: t0.addingTimeInterval(0.5)))

        // After timeout (> 1.0s): Space routes to Quick Look again.
        XCTAssertFalse(ts.isActive(at: t0.addingTimeInterval(1.5)))
    }
}
