import XCTest

final class GitStatusRulesTests: XCTestCase {

    func testParseCleanBranchAndAheadBehind() {
        let clean = GitStatusRules.parsePorcelainV1Z("## main...origin/main\0")
        XCTAssertEqual(clean.branch, "main")
        XCTAssertEqual(clean.ahead, 0)
        XCTAssertEqual(clean.behind, 0)
        XCTAssertTrue(clean.isClean)
        XCTAssertTrue(clean.fileBadges.isEmpty)

        let diverged = GitStatusRules.parsePorcelainV1Z(
            "## release/1.0.7...origin/release/1.0.7 [ahead 3, behind 2]\0"
        )
        XCTAssertEqual(diverged.branch, "release/1.0.7")
        XCTAssertEqual(diverged.ahead, 3)
        XCTAssertEqual(diverged.behind, 2)
        XCTAssertTrue(diverged.isClean)

        let gone = GitStatusRules.parsePorcelainV1Z("## feat/gone...origin/feat/gone [gone]\0")
        XCTAssertEqual(gone.branch, "feat/gone")
        XCTAssertEqual(gone.ahead, 0)
        XCTAssertEqual(gone.behind, 0)
    }

    func testParseDetachedHeadAndUnbornBranchHeaders() {
        let detached = GitStatusRules.parsePorcelainV1Z("## HEAD (no branch)\0")
        XCTAssertEqual(detached.branch, "HEAD")
        XCTAssertEqual(detached.ahead, 0)
        XCTAssertEqual(detached.behind, 0)

        let unbornModern = GitStatusRules.parsePorcelainV1Z("## No commits yet on main\0")
        XCTAssertEqual(unbornModern.branch, "main")

        let unbornLegacy = GitStatusRules.parsePorcelainV1Z("## Initial commit on trunk\0")
        XCTAssertEqual(unbornLegacy.branch, "trunk")
    }

    func testParseNulSeparatedRecordsWithRenamesCopiesConflictsAndUntracked() {
        // Note: in porcelain v1 `-z`, rename/copy entries emit `XY dest\0orig\0`.
        // The original source path below intentionally starts with `"?? "` as a positive control:
        // a parser that forgets to consume the second NUL token on `R` would miscount it as untracked.
        let payload = [
            "## agent/antigravity-XF-T42-W5cd...origin/main [ahead 1]",
            "M  XFinder/Views/Browser/StatusBarView.swift",
            " M XFinder/Views/Browser/BrowserContextMenu.swift",
            "MM XFinder/Core/Browser/BothChanged.swift",
            "R  XFinder/Core/Browser/Renamed File.swift",
            "?? old_path_must_be_consumed_by_rename.swift",
            "C  XFinder/Core/Browser/Copied.swift",
            "XFinder/Core/Browser/SourceOfCopy.swift",
            "UU XFinder/Core/Browser/MergeConflict.swift",
            "?? XFinder/Core/Browser/UntrackedFile.swift",
            "?? untracked_folder/",
            "!! ignored_artifact.o",
            "",
        ].joined(separator: "\0")

        let summary = GitStatusRules.parsePorcelainV1Z(payload)
        XCTAssertEqual(summary.branch, "agent/antigravity-XF-T42-W5cd")
        XCTAssertEqual(summary.ahead, 1)
        XCTAssertEqual(summary.behind, 0)

        // Staged: M (StatusBarView), MM (BothChanged), R (Renamed File), C (Copied) = 4
        XCTAssertEqual(summary.staged, 4)
        // Modified: _M (BrowserContextMenu), MM (BothChanged), UU (MergeConflict) = 3
        XCTAssertEqual(summary.modified, 3)
        // Untracked: UntrackedFile.swift + untracked_folder = 2 (NOT 3!)
        XCTAssertEqual(summary.untracked, 2)
        XCTAssertFalse(summary.isClean)

        XCTAssertEqual(summary.fileBadges["XFinder/Views/Browser/StatusBarView.swift"], .staged)
        XCTAssertEqual(summary.fileBadges["XFinder/Views/Browser/BrowserContextMenu.swift"], .modified)
        XCTAssertEqual(summary.fileBadges["XFinder/Core/Browser/BothChanged.swift"], .modified)
        XCTAssertEqual(summary.fileBadges["XFinder/Core/Browser/Renamed File.swift"], .staged)
        XCTAssertEqual(summary.fileBadges["XFinder/Core/Browser/Copied.swift"], .staged)
        XCTAssertEqual(summary.fileBadges["XFinder/Core/Browser/MergeConflict.swift"], .conflict)
        XCTAssertEqual(summary.fileBadges["XFinder/Core/Browser/UntrackedFile.swift"], .untracked)
        XCTAssertEqual(summary.fileBadges["untracked_folder"], .untracked)
        XCTAssertNil(summary.fileBadges["ignored_artifact.o"])
        XCTAssertNil(summary.fileBadges["old_path_must_be_consumed_by_rename.swift"])
    }

    func testFindRepositoryRootSupportsDirectoryWorktreeFileAnd16ParentLimit() throws {
        let sandbox = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("xf-gitrules-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // 1. Standard `.git` directory
        let repoA = sandbox.appendingPathComponent("repo-dir", isDirectory: true)
        let gitDir = repoA.appendingPathComponent(".git", isDirectory: true)
        let nestedA = repoA.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedA, withIntermediateDirectories: true)
        XCTAssertEqual(GitStatusRules.findRepositoryRoot(startingAt: nestedA.path), repoA.path)

        // 2. Git worktree `.git` file (`gitdir: ...`)
        let repoWT = sandbox.appendingPathComponent("repo-worktree", isDirectory: true)
        let nestedWT = repoWT.appendingPathComponent("src/module", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedWT, withIntermediateDirectories: true)
        let gitFile = repoWT.appendingPathComponent(".git", isDirectory: false)
        try Data("gitdir: /tmp/main-repo/.git/worktrees/wt-1\n".utf8).write(to: gitFile)
        XCTAssertEqual(GitStatusRules.findRepositoryRoot(startingAt: nestedWT.path), repoWT.path)

        // 3. Invalid `.git` regular file (not a gitdir pointer) must NOT match
        let fakeRepo = sandbox.appendingPathComponent("not-a-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)
        try Data("plain text file".utf8).write(to: fakeRepo.appendingPathComponent(".git"))
        XCTAssertNil(GitStatusRules.findRepositoryRoot(startingAt: fakeRepo.path))

        // 4. Exactly 16 parent hops succeeds; 17 parent hops returns nil
        var sixteenDeep = repoWT
        for idx in 1...16 {
            sixteenDeep.appendPathComponent("d\(idx)", isDirectory: true)
        }
        let seventeenDeep = sixteenDeep.appendingPathComponent("d17", isDirectory: true)
        try FileManager.default.createDirectory(at: seventeenDeep, withIntermediateDirectories: true)

        XCTAssertEqual(GitStatusRules.findRepositoryRoot(startingAt: sixteenDeep.path, maxLevels: 16), repoWT.path)
        XCTAssertNil(GitStatusRules.findRepositoryRoot(startingAt: seventeenDeep.path, maxLevels: 16))
    }
}
