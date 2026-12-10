import Foundation

enum GitBadge: String, Sendable, Equatable, Hashable, CaseIterable {
    case modified
    case staged
    case untracked
    case conflict
}

struct GitStatusSummary: Sendable, Equatable {
    let branch: String?
    let ahead: Int
    let behind: Int
    let staged: Int
    let modified: Int
    let untracked: Int
    let fileBadges: [String: GitBadge]

    var isClean: Bool {
        staged == 0 && modified == 0 && untracked == 0
    }
}

/// XF-T42-W5c — pure Foundation parser and repository-root locator for Browser Git status.
enum GitStatusRules {

    enum GitMarkerKind: Sendable, Equatable {
        case none
        case directory
        case worktreeFile
    }

    static let defaultMaxParentLevels = 16

    /// Walks up at most `maxLevels` parent directories from `path` (checking `path` itself at level 0, then up to
    /// `maxLevels` parent hops) looking for a valid `.git` directory or `.git` worktree/submodule pointer file.
    static func findRepositoryRoot(
        startingAt path: String,
        maxLevels: Int = defaultMaxParentLevels,
        markerKind: (String) -> GitMarkerKind = defaultMarkerKind
    ) -> String? {
        guard path.hasPrefix("/"), maxLevels >= 0 else { return nil }
        var current = trimTrailingSlashes(path)
        for level in 0...maxLevels {
            let candidate = current == "/" ? "/.git" : current + "/.git"
            if markerKind(candidate) != .none {
                return current
            }
            if level == maxLevels || current == "/" {
                break
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == current {
                break
            }
            current = parent
        }
        return nil
    }

    static func defaultMarkerKind(at gitPath: String) -> GitMarkerKind {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDir) else {
            return .none
        }
        if isDir.boolValue {
            return .directory
        }
        guard let handle = FileHandle(forReadingAtPath: gitPath) else {
            return .none
        }
        defer { try? handle.close() }
        guard let headData = try? handle.read(upToCount: 512),
              let headText = String(data: headData, encoding: .utf8) else {
            return .none
        }
        let trimmed = headText.drop { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
        return trimmed.hasPrefix("gitdir:") ? .worktreeFile : .none
    }

    /// Parses `git status --porcelain=v1 -z -b` raw output into branch metadata, ahead/behind counts,
    /// staged/modified/untracked totals, and per-file badges keyed by repository-relative path.
    static func parsePorcelainV1Z(_ data: Data) -> GitStatusSummary {
        guard !data.isEmpty else {
            return GitStatusSummary(
                branch: nil, ahead: 0, behind: 0,
                staged: 0, modified: 0, untracked: 0, fileBadges: [:]
            )
        }

        var records: [Data] = data.split(separator: 0, omittingEmptySubsequences: false).map { Data($0) }
        if records.last?.isEmpty == true {
            records.removeLast()
        }

        var branch: String? = nil
        var ahead = 0
        var behind = 0
        var staged = 0
        var modified = 0
        var untracked = 0
        var fileBadges: [String: GitBadge] = [:]

        var index = 0
        if let first = records.first, first.starts(with: [0x23, 0x23, 0x20]) { // "## "
            let header = String(decoding: first.dropFirst(3), as: UTF8.self)
            let parsed = parseBranchHeader(header)
            branch = parsed.branch
            ahead = parsed.ahead
            behind = parsed.behind
            index = 1
        }

        while index < records.count {
            let record = records[index]
            index += 1

            guard record.count >= 4 else { continue }
            let b0 = record[record.startIndex]
            let b1 = record[record.startIndex + 1]
            let b2 = record[record.startIndex + 2]
            guard b2 == 0x20 else { continue }

            let x = Character(UnicodeScalar(b0))
            let y = Character(UnicodeScalar(b1))
            let rawPath = String(decoding: record.dropFirst(3), as: UTF8.self)
            let normalizedPath = trimTrailingSlashRelative(rawPath)

            // In `-z` porcelain v1, rename (`R`) and copy (`C`) records write destination first and
            // append a second NUL-terminated token carrying the original source path (`XY to\0from\0`).
            if x == "R" || x == "C" || y == "R" || y == "C" {
                if index < records.count {
                    index += 1
                }
            }

            guard !normalizedPath.isEmpty else { continue }

            if x == "!" && y == "!" {
                continue
            }

            if x == "?" && y == "?" {
                untracked += 1
                fileBadges[normalizedPath] = .untracked
                continue
            }

            if isUnmerged(x: x, y: y) {
                modified += 1
                fileBadges[normalizedPath] = .conflict
                continue
            }

            let indexChanged = x != " " && x != "?" && x != "!"
            let worktreeChanged = y != " " && y != "?" && y != "!"

            if indexChanged { staged += 1 }
            if worktreeChanged { modified += 1 }

            if worktreeChanged {
                fileBadges[normalizedPath] = .modified
            } else if indexChanged {
                fileBadges[normalizedPath] = .staged
            }
        }

        return GitStatusSummary(
            branch: branch,
            ahead: ahead,
            behind: behind,
            staged: staged,
            modified: modified,
            untracked: untracked,
            fileBadges: fileBadges
        )
    }

    static func parsePorcelainV1Z(_ string: String) -> GitStatusSummary {
        parsePorcelainV1Z(Data(string.utf8))
    }

    // MARK: - Private helpers

    private static func parseBranchHeader(_ rawHeader: String) -> (branch: String?, ahead: Int, behind: Int) {
        let header = rawHeader.trimmingCharacters(in: .newlines)
        guard !header.isEmpty else { return (nil, 0, 0) }

        var ahead = 0
        var behind = 0
        var beforeBracket = header

        if header.hasSuffix("]"), let bracketRange = header.range(of: " [", options: .backwards) {
            let inside = header[bracketRange.upperBound..<header.index(before: header.endIndex)]
            if !inside.hasPrefix("no branch") {
                beforeBracket = String(header[..<bracketRange.lowerBound])
                for token in inside.split(separator: ",") {
                    let part = token.trimmingCharacters(in: .whitespaces)
                    if part.hasPrefix("ahead "), let n = Int(part.dropFirst("ahead ".count)), n > 0 {
                        ahead = n
                    } else if part.hasPrefix("behind "), let n = Int(part.dropFirst("behind ".count)), n > 0 {
                        behind = n
                    }
                }
            }
        }

        for unbornPrefix in ["No commits yet on ", "Initial commit on "] {
            if beforeBracket.hasPrefix(unbornPrefix) {
                let rest = String(beforeBracket.dropFirst(unbornPrefix.count))
                let name = rest.range(of: "...").map { String(rest[..<$0.lowerBound]) } ?? rest
                return (name.isEmpty ? nil : name, ahead, behind)
            }
        }

        if beforeBracket == "HEAD" || beforeBracket.hasPrefix("HEAD (") {
            return ("HEAD", ahead, behind)
        }

        if let dots = beforeBracket.range(of: "...") {
            let local = String(beforeBracket[..<dots.lowerBound])
            return (local.isEmpty ? nil : local, ahead, behind)
        }

        return (beforeBracket, ahead, behind)
    }

    private static func isUnmerged(x: Character, y: Character) -> Bool {
        if x == "U" || y == "U" { return true }
        if x == "A" && y == "A" { return true }
        if x == "D" && y == "D" { return true }
        return false
    }

    private static func trimTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func trimTrailingSlashRelative(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
