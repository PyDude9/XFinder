import XCTest

final class BrowserPaletteRulesTests: XCTestCase {
    private func item(_ id: String, _ title: String, kind: BrowserPaletteRules.Kind = .location, aliases: [String] = []) -> BrowserPaletteRules.Item {
        .init(id: id, title: title, subtitle: "", target: id, kind: kind, aliases: aliases)
    }
    func testUsageRanksTiesButNotBetterMatches() {
        let items = [item("a", "Alpha"), item("b", "Alpha"), item("c", "A l p h a")]
        XCTAssertEqual(BrowserPaletteRules.rank(query: "", items: items, usage: ["b": 5], destinationsOnly: false).map(\.id), ["b", "a", "c"])
        XCTAssertEqual(BrowserPaletteRules.rank(query: "Alpha", items: items, usage: ["c": 100], destinationsOnly: false).map(\.id), ["a", "b", "c"])
    }
    func testModesAliasAndStableOrder() {
        let items = [item("folder", "Project", aliases: ["biệt danh"]), item("cmd", "Rename", kind: .command), item("move", "Move", kind: .move)]
        XCTAssertEqual(BrowserPaletteRules.rank(query: "biet danh", items: items, usage: [:], destinationsOnly: false).map(\.id), ["folder"])
        XCTAssertEqual(BrowserPaletteRules.rank(query: ">", items: items, usage: [:], destinationsOnly: false).map(\.id), ["cmd", "move"])
        XCTAssertEqual(BrowserPaletteRules.rank(query: "", items: items, usage: [:], destinationsOnly: true).map(\.id), ["folder"])
    }
    /// XF-T39 (Q-T39-1): a saved workspace is found by its name or by "workspace", never offered as a move destination,
    /// and never in command mode (FileOctopus: "Folders, tabs and workspaces — type > for commands").
    func testWorkspacesAreQuickOpenItemsOnly() {
        let items = [item("ws", "Dự án Q4", kind: .workspace, aliases: ["workspace", "Dự án Q4"]), item("folder", "Q4 reports"),
                     item("cmd", "Rename", kind: .command)]
        XCTAssertEqual(BrowserPaletteRules.rank(query: "du an", items: items, usage: [:], destinationsOnly: false).map(\.id), ["ws"])
        XCTAssertEqual(BrowserPaletteRules.rank(query: "workspace", items: items, usage: [:], destinationsOnly: false).map(\.id), ["ws"])
        XCTAssertEqual(BrowserPaletteRules.rank(query: "", items: items, usage: [:], destinationsOnly: true).map(\.id), ["folder"])
        XCTAssertEqual(BrowserPaletteRules.rank(query: ">", items: items, usage: [:], destinationsOnly: false).map(\.id), ["cmd"])
    }

    func testCorruptUsageAndBoundedHistory() throws {
        XCTAssertTrue(BrowserPaletteRules.usage(Data("bad".utf8)).isEmpty)
        let original = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: (0..<600).map { ("id\($0)", 1) }))
        let result = BrowserPaletteRules.usage(BrowserPaletteRules.recording("chosen", in: original))
        XCTAssertEqual(result.count, 512); XCTAssertEqual(result["chosen"], 1)
    }
    func testTypedMovePathDoesNotProbeDiskWhileTyping() {
        let path = "/tmp/new-destination"
        for length in 1...path.count {
            let typed = String(path.prefix(length))
            var probes: [String] = []
            let prepared = BrowserPaletteRules.preparing(
                [item(typed, typed), item("alias-folder", "Folder"), item("alias-file", "File"),
                 item("cached-folder", "Cached"), item("command", "Command", kind: .command)],
                destinationsOnly: true, typedPath: typed, knownKinds: [typed: false, "cached-folder": true]
            ) { target in
                probes.append(target)
                return target == "alias-folder"
            }
            XCTAssertEqual(probes, ["alias-folder", "alias-file"])
            XCTAssertNil(prepared[0].isDirectory)
            XCTAssertEqual(BrowserPaletteRules.rank(query: "", items: prepared, usage: [:], destinationsOnly: true).map(\.id),
                           [typed, "alias-folder", "cached-folder"])
        }
    }
    func testQuickOpenPreparationDoesNotProbeUnknownCandidates() {
        let items = [item("alias", "Unknown")]
        XCTAssertEqual(BrowserPaletteRules.preparing(items, destinationsOnly: false, typedPath: nil, knownKinds: [:]) { _ in
            XCTFail("Quick Open must not probe candidate paths")
            return false
        }, items)
    }
    func testExplicitCmdKOverrideKeepsOwnership() {
        var keys = KeyBindings()
        keys.overrides[BrowserCommand.connectToServer.rawValue] = .init(primary: KeyChord("k", command: true), extra: nil)
        XCTAssertEqual(keys.command(for: KeyChord("k", command: true)), .connectToServer)
        XCTAssertNil(keys.binding(for: .quickOpen).primary)
        XCTAssertEqual(keys.command(for: KeyChord("p", command: true, control: true)), .quickOpen)
    }
    func testDefaultShortcutAndAliasRespectOverrides() {
        var keys = KeyBindings()
        XCTAssertEqual(keys.command(for: KeyChord("k", command: true)), .quickOpen)
        XCTAssertEqual(keys.command(for: KeyChord("p", command: true, control: true)), .quickOpen)
        keys.overrides[BrowserCommand.quickOpen.rawValue] = .empty
        XCTAssertNil(keys.command(for: KeyChord("k", command: true)))
        XCTAssertNil(keys.command(for: KeyChord("p", command: true, control: true)))
    }

    func testPreparedIndexMatchesDirectRankAcrossModes() {
        let items = [
            item("folder-1", "Dự án Q4", aliases: ["project", "/Users/test/Projects"]),
            item("folder-2", "Tài liệu", aliases: ["documents"]),
            item("cmd-1", "Đổi tên", kind: .command, aliases: ["rename", "Rename"]),
            item("ws-1", "Workspace Chính", kind: .workspace, aliases: ["workspace", "Workspace Chính"]),
            item("move-1", "Di chuyển đến…", kind: .move, aliases: ["move"]),
        ]
        let index = BrowserPaletteRules.PreparedIndex(items: items)
        let usage = ["folder-2": 3, "cmd-1": 2]
        for query in ["", "du an", "project", ">", ">doi ten", "workspace", "nonexistent"] {
            for destOnly in [false, true] {
                let expected = BrowserPaletteRules.rank(query: query, items: items, usage: usage, destinationsOnly: destOnly)
                let actual = BrowserPaletteRules.rank(query: query, index: index, usage: usage, destinationsOnly: destOnly)
                XCTAssertEqual(actual, expected, "Mismatch for query=\(query), destOnly=\(destOnly)")
            }
        }
    }

    func testPreparedIndexHandlesEmptyAndZeroLimit() {
        let empty = BrowserPaletteRules.PreparedIndex(items: [])
        XCTAssertTrue(BrowserPaletteRules.rank(query: "abc", index: empty, usage: [:], destinationsOnly: false).isEmpty)
        let one = BrowserPaletteRules.PreparedIndex(items: [item("a", "Alpha")])
        XCTAssertTrue(BrowserPaletteRules.rank(query: "", index: one, usage: [:], destinationsOnly: false, limit: 0).isEmpty)
    }

    func testPreparedIndexBenchmark3000Items() {
        let items: [BrowserPaletteRules.Item] = (0..<3000).map { i in
            item("path:\(i)", "Thư mục dự án \(i)", aliases: ["project-\(i)", "/Users/wolong/Work/Project-\(i)"])
        }
        let index = BrowserPaletteRules.PreparedIndex(items: items)
        let start = CFAbsoluteTimeGetCurrent()
        let ranked = BrowserPaletteRules.rank(query: "du an 299", index: index, usage: ["path:2999": 5], destinationsOnly: false)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        XCTAssertFalse(ranked.isEmpty)
        XCTAssertEqual(ranked.first?.id, "path:2999")
        XCTAssertLessThan(elapsedMs, 500, "Pre-folded 3000-item rank took \(elapsedMs) ms")
    }
}
