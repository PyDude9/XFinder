import Foundation

/// Bounded local usage, stable fuzzy ranking and mode filtering, independent of the window.
enum BrowserPaletteRules {
    static let usageKey = "palette.usage"
    static let usageLimit = 512
    /// XF-T39 (Q-T39-1): `.workspace` — a saved workspace, opened by name from Quick Open (FileOctopus: "Folders, tabs
    /// and workspaces — type > for commands"); never a move destination, never in command mode.
    enum Kind: String, Sendable { case location, command, move, workspace }
    struct Item: Equatable, Identifiable, Sendable {
        let id: String
        let title: String
        let subtitle: String
        let target: String
        let kind: Kind
        let aliases: [String]
        var isDirectory: Bool? = nil
    }
    /// Resolve snapshot aliases once, but leave a typed target for commit-time validation.
    static func preparing(_ items: [Item], destinationsOnly: Bool, typedPath: String?,
                          knownKinds: [String: Bool], isDirectory: (String) -> Bool) -> [Item] {
        guard destinationsOnly else { return items }
        return items.map { original in
            var item = original
            if item.kind == .location, item.isDirectory == nil, item.target != typedPath {
                item.isDirectory = knownKinds[item.target] ?? isDirectory(item.target)
            }
            return item
        }
    }
    static func usage(_ data: Data) -> [String: Int] {
        let decoded = (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
        return decoded.filter { !$0.key.isEmpty && $0.value > 0 }.mapValues { min($0, 1_000_000) }
    }
    static func recording(_ id: String, in data: Data) -> Data {
        var values = usage(data)
        values[id] = min((values[id] ?? 0) + 1, 1_000_000)
        let keep = values.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(usageLimit)
        return (try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) }))) ?? data
    }
    /// Pre-folded candidate index built once per snapshot so keystroke ranking folds only the query once.
    struct PreparedIndex: Sendable {
        struct Entry: Sendable {
            let item: Item
            let foldedTitle: [Character]
            let foldedAliases: [[Character]]
        }

        let entries: [Entry]

        init(items: [Item]) {
            self.entries = items.map { item in
                Entry(
                    item: item,
                    foldedTitle: Array(BrowserCommands.fold(item.title)),
                    foldedAliases: item.aliases.map { Array(BrowserCommands.fold($0)) }
                )
            }
        }
    }

    static func rank(query: String, items: [Item], usage: [String: Int], destinationsOnly: Bool, limit: Int = 50) -> [Item] {
        rank(query: query, index: PreparedIndex(items: items), usage: usage, destinationsOnly: destinationsOnly, limit: limit)
    }

    static func rank(query: String, index: PreparedIndex, usage: [String: Int], destinationsOnly: Bool, limit: Int = 50) -> [Item] {
        let cap = max(0, limit)
        guard cap > 0 else { return [] }
        let mode = BrowserCommands.commandMode(query)
        let search = mode.isCommand ? mode.rest : query
        let foldedQuery = search.isEmpty ? [Character]() : Array(BrowserCommands.fold(search))

        var matched: [(index: Int, item: Item, score: Int, useCount: Int)] = []
        matched.reserveCapacity(min(index.entries.count, cap * 2))

        for (offset, entry) in index.entries.enumerated() {
            let item = entry.item
            if destinationsOnly && (item.kind != .location || item.isDirectory == false) { continue }
            if mode.isCommand && (item.kind == .location || item.kind == .workspace) { continue }

            let bestScore: Int
            if foldedQuery.isEmpty {
                bestScore = 0
            } else {
                var best = BrowserCommands.scoreFolded(query: foldedQuery, candidate: entry.foldedTitle)
                for alias in entry.foldedAliases {
                    if let s = BrowserCommands.scoreFolded(query: foldedQuery, candidate: alias) {
                        if let current = best {
                            if s > current { best = s }
                        } else {
                            best = s
                        }
                    }
                }
                guard let resolved = best else { continue }
                bestScore = resolved
            }
            matched.append((offset, item, bestScore, usage[item.id] ?? 0))
        }

        matched.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.useCount != $1.useCount { return $0.useCount > $1.useCount }
            return $0.index < $1.index
        }
        return matched.prefix(cap).map(\.item)
    }
}
