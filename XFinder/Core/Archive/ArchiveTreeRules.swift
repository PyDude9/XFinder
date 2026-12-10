import Foundation

/// XF-T42-W5a — Pure rules for browsing archives as virtual folders in XFinder Browser.
///
/// Foundation-only (no AppKit/SwiftUI/Process), symlinked into `Tests/XFinderLogicTests/` so every
/// path encoding, traversal refusal, implicit directory synthesis, size/mtime roll-up, breadcrumb chain,
/// `bsdtar` glob escaping, and preview-cache LRU eviction decision is unit-testable in isolation.
enum PaneLocation: Hashable, Sendable {
    case disk(String)
    case archive(archivePath: String, innerPath: String)

    var isArchive: Bool {
        if case .archive = self { return true }
        return false
    }

    var encodedPath: String {
        ArchiveTreeRules.encodeLocation(self)
    }
}

/// Lightweight table-of-contents record read from an archive header without inflating payload bytes.
struct ArchiveTOCEntry: Sendable, Equatable {
    var rawPath: String
    var size: Int64
    var modified: Date?
    var kind: ArchiveManifestEntry.Kind
    var linkTarget: String?

    init(
        rawPath: String,
        size: Int64,
        modified: Date? = nil,
        kind: ArchiveManifestEntry.Kind = .regular,
        linkTarget: String? = nil
    ) {
        self.rawPath = rawPath
        self.size = size
        self.modified = modified
        self.kind = kind
        self.linkTarget = linkTarget
    }
}

/// One materialized child inside a virtual archive folder level.
struct ArchiveVirtualNode: Sendable, Equatable {
    var name: String
    /// Normalized relative path inside the archive (`"sub/dir"` or `"sub/report.pdf"`), never leading/trailing `/`.
    var innerPath: String
    /// Raw spelling from the archive header when an explicit entry exists (e.g. `"./sub/report.pdf"`), nil for
    /// implicit intermediate directories synthesized from deeper descendants.
    var rawArchivePath: String?
    var isDirectory: Bool
    var isSymlink: Bool
    /// Declared size for a file, or aggregated logical size of all regular-file descendants for a directory.
    var size: Int64
    var modified: Date
    var isHidden: Bool
}

enum ArchiveTreeRules {

    static let archiveScheme = "xfinder-archive://"

    // MARK: - Supported Browsable Extensions

    /// Compound extensions checked before single-dot `pathExtension`.
    private static let compoundArchiveExtensions: [String] = [
        ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lzma",
    ]

    /// Single-suffix archive formats supported by system `libarchive` / `bsdtar`.
    /// Deliberately excludes document/bundle containers (`.app`, `.docx`, `.pages`, `.epub`, `.ipa`) so
    /// double-clicking user documents or app bundles keeps launching their owning app.
    private static let singleArchiveExtensions: Set<String> = [
        "zip", "tar", "tgz", "tbz", "tbz2", "txz", "tzst", "tlz", "7z", "cpio", "iso", "xar",
    ]

    /// Known macOS bundle/package extensions that must never be intercepted as archives.
    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "pages", "numbers", "key", "rtfd",
        "photoslibrary", "xcodeproj", "playground", "pkg", "mpkg",
    ]

    static func isBrowsableArchive(path: String, isDirectory: Bool = false, isPackage: Bool = false) -> Bool {
        guard !isDirectory, !isPackage else { return false }
        let fileName = (path as NSString).lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else { return false }
        let lower = fileName.lowercased()

        let singleExt = (lower as NSString).pathExtension
        if packageExtensions.contains(singleExt) {
            return false
        }

        for compound in compoundArchiveExtensions {
            if lower.hasSuffix(compound), lower.count > compound.count {
                let stem = lower.dropLast(compound.count)
                return !stem.isEmpty && stem != "."
            }
        }

        guard !singleExt.isEmpty else { return false }
        let stem = (lower as NSString).deletingPathExtension
        guard !stem.isEmpty, stem != "." else { return false }
        return singleArchiveExtensions.contains(singleExt)
    }

    // MARK: - Location Encoding & Decoding

    /// Encodes a `PaneLocation` into the string stored in `PaneState.path`, `PaneHistory`, and `TabSnapshot`.
    ///
    /// Format for `.archive`:
    /// - Root (`innerPath == ""`): `"xfinder-archive:///Users/me/Photos.zip"`
    ///   (`(path as NSString).lastPathComponent == "Photos.zip"`).
    /// - Subpath (`innerPath == "2026/Summer"`): `"xfinder-archive:///Users/me/Photos.zip!/2026/Summer"`
    ///   (`(path as NSString).lastPathComponent == "Summer"`).
    ///
    /// `%` and `!` inside `archivePath` are escaped in a single pass (`%25`, `%21`) so the first `!` after the scheme
    /// is unambiguously the archive/inner boundary while spaces and Vietnamese characters remain human-readable.
    static func encodeLocation(_ location: PaneLocation) -> String {
        switch location {
        case .disk(let path):
            return path
        case .archive(let archivePath, let rawInner):
            let cleanArchive = normalizeDiskArchivePath(archivePath) ?? archivePath
            let escapedArchive = escapeArchivePath(cleanArchive)
            let cleanInner = normalizeInnerPath(rawInner) ?? ""
            if cleanInner.isEmpty {
                return archiveScheme + escapedArchive
            }
            return archiveScheme + escapedArchive + "!/" + cleanInner
        }
    }

    /// Parent string passed to `DirectoryEntry(name:parentPath:internedExt:...)` so `DirectoryEntry.joinPath`
    /// (`parent + "/" + name`) produces the exact `encodeLocation(.archive(archivePath:innerPath:))` string
    /// without duplicating prefixes per entry.
    static func virtualParentJoinPrefix(archivePath: String, innerPath: String) -> String {
        let cleanArchive = normalizeDiskArchivePath(archivePath) ?? archivePath
        let escapedArchive = escapeArchivePath(cleanArchive)
        let cleanInner = normalizeInnerPath(innerPath) ?? ""
        if cleanInner.isEmpty {
            return archiveScheme + escapedArchive + "!"
        }
        return archiveScheme + escapedArchive + "!/" + cleanInner
    }

    /// Decodes a `PaneState.path` string into `PaneLocation`, or returns `nil` when `raw` is another virtual scheme
    /// (such as `xfinder-virtual://`) or contains an unsafe archive/inner path (`..`, control characters, NUL, etc.).
    static func decodeLocation(_ raw: String) -> PaneLocation? {
        if raw.hasPrefix(archiveScheme) {
            let rest = String(raw.dropFirst(archiveScheme.count))
            guard !rest.isEmpty else { return nil }

            let escapedArchive: String
            let rawInnerPart: String
            if let bangIndex = rest.firstIndex(of: "!") {
                escapedArchive = String(rest[..<bangIndex])
                let afterBang = rest[rest.index(after: bangIndex)...]
                if afterBang.isEmpty || afterBang == "/" {
                    rawInnerPart = ""
                } else if afterBang.hasPrefix("/") {
                    rawInnerPart = String(afterBang.dropFirst())
                } else {
                    return nil
                }
            } else {
                escapedArchive = rest
                rawInnerPart = ""
            }

            guard let unescapedArchive = unescapeArchivePath(escapedArchive),
                  let validArchive = normalizeDiskArchivePath(unescapedArchive)
            else {
                return nil
            }

            if rawInnerPart.isEmpty {
                return .archive(archivePath: validArchive, innerPath: "")
            }
            guard let validInner = normalizeInnerPath(rawInnerPart), !validInner.isEmpty else {
                return nil
            }
            return .archive(archivePath: validArchive, innerPath: validInner)
        }

        if raw.hasPrefix("/") {
            guard !raw.utf8.contains(0) else { return nil }
            return .disk(raw)
        }

        return nil
    }

    static func isArchiveVirtualPath(_ path: String) -> Bool {
        path.hasPrefix(archiveScheme)
    }

    static func parseArchiveVirtualPath(_ path: String) -> (archivePath: String, innerPath: String)? {
        guard path.hasPrefix(archiveScheme),
              case .archive(let archivePath, let innerPath) = decodeLocation(path)
        else {
            return nil
        }
        return (archivePath, innerPath)
    }

    // MARK: - Path Validation & Normalization

    /// Validates an inner archive path using `ArchiveSafetyRules.components`.
    /// - Empty `""`, `"."`, `"./"`, `"/"` normalize to `""` (the archive root).
    /// - Any `..`, leading `/` with non-empty path (when called on raw archive entries, use `safeEntryComponents`),
    ///   `:`, `\`, UNC prefix, or control character returns `nil`.
    static func normalizeInnerPath(_ raw: String, limits: ArchiveSafetyRules.Limits = .proposed) -> String? {
        if raw.isEmpty || raw == "." || raw == "./" {
            return ""
        }
        var reasons: [ArchiveSafetyRules.Reason] = []
        guard let comps = ArchiveSafetyRules.components(of: raw, limits: limits, into: &reasons),
              reasons.isEmpty
        else {
            return nil
        }
        guard raw.utf8.count <= limits.maxPathBytes else { return nil }
        return comps.joined(separator: "/")
    }

    /// Validates an entry's `rawPath` straight from an archive header.
    /// Returns `[]` for harmless root entries (`"."` or `"./"`), `nil` for any hostile path.
    static func safeEntryComponents(
        rawPath: String,
        limits: ArchiveSafetyRules.Limits = .proposed
    ) -> [String]? {
        guard rawPath.utf8.count <= limits.maxPathBytes else { return nil }
        var reasons: [ArchiveSafetyRules.Reason] = []
        guard let comps = ArchiveSafetyRules.components(of: rawPath, limits: limits, into: &reasons),
              reasons.isEmpty
        else {
            return nil
        }
        return comps
    }

    /// Validates that a symlink or hardlink inside the archive stays strictly inside the archive root.
    static func isSafeArchiveLink(
        entryComponents: [String],
        kind: ArchiveManifestEntry.Kind,
        linkTarget: String?,
        limits: ArchiveSafetyRules.Limits = .proposed
    ) -> Bool {
        guard kind == .symlink || kind == .hardlink else { return true }
        guard let target = linkTarget, !target.isEmpty else { return false }
        if target.utf8.contains(0) { return false }
        if target.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return false }
        if target.hasPrefix("/") || target.hasPrefix("~") || target.contains("\\") || target.contains(":") {
            return false
        }

        if kind == .hardlink {
            var scratch: [ArchiveSafetyRules.Reason] = []
            guard let comps = ArchiveSafetyRules.components(of: target, limits: limits, into: &scratch),
                  scratch.isEmpty, !comps.isEmpty
            else {
                return false
            }
            return true
        }

        // Lexical containment relative to the symlink's parent directory inside the archive.
        var resolved = Array(entryComponents.dropLast())
        for part in target.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if resolved.isEmpty { return false }
                resolved.removeLast()
            } else {
                resolved.append(String(part))
            }
        }
        return resolved.count <= limits.maxPathComponents
    }

    private static func normalizeDiskArchivePath(_ raw: String) -> String? {
        guard raw.hasPrefix("/"), !raw.utf8.contains(0) else { return nil }
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return nil }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        for part in parts {
            if part == "." || part == ".." { return nil }
        }
        return "/" + parts.joined(separator: "/")
    }

    private static func escapeArchivePath(_ path: String) -> String {
        guard path.contains("%") || path.contains("!") else { return path }
        var out = ""
        out.reserveCapacity(path.count + 4)
        for ch in path {
            switch ch {
            case "%": out.append("%25")
            case "!": out.append("%21")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func unescapeArchivePath(_ escaped: String) -> String? {
        guard escaped.contains("%") else { return escaped }
        var out = ""
        out.reserveCapacity(escaped.count)
        var idx = escaped.startIndex
        while idx < escaped.endIndex {
            let ch = escaped[idx]
            if ch == "%" {
                let n1 = escaped.index(after: idx)
                guard n1 < escaped.endIndex,
                      let n3 = escaped.index(n1, offsetBy: 2, limitedBy: escaped.endIndex)
                else {
                    return nil
                }
                let code = escaped[n1..<n3]
                if code == "21" {
                    out.append("!")
                } else if code == "25" {
                    out.append("%")
                } else {
                    return nil
                }
                idx = n3
            } else {
                out.append(ch)
                idx = escaped.index(after: idx)
            }
        }
        return out
    }

    // MARK: - Virtual Directory Hierarchy Synthesis

    /// Builds the direct children at `atInnerPath` from a flat archive TOC list.
    ///
    /// - Synthesizes implicit intermediate directories when an archive omits explicit directory headers
    ///   (e.g. a ZIP storing `"a/b/c.txt"` directly).
    /// - Aggregates regular-file sizes and the latest `modified` timestamp onto parent folders.
    /// - Deduplicates case/canonical collisions (`ArchiveSafetyRules.asciiFold`) matching APFS semantics.
    /// - Drops any entry failing `ArchiveSafetyRules` path or link containment checks.
    static func virtualChildren(
        entries: [ArchiveTOCEntry],
        atInnerPath: String,
        defaultDate: Date = Date(timeIntervalSince1970: 0),
        limits: ArchiveSafetyRules.Limits = .proposed
    ) -> [ArchiveVirtualNode] {
        let prefixComponents: [String]
        if atInnerPath.isEmpty || atInnerPath == "." || atInnerPath == "./" {
            prefixComponents = []
        } else {
            guard let clean = normalizeInnerPath(atInnerPath, limits: limits) else { return [] }
            prefixComponents = clean.isEmpty ? [] : clean.split(separator: "/").map(String.init)
        }

        let depth = prefixComponents.count
        let foldedPrefix = prefixComponents.map(ArchiveSafetyRules.asciiFold)

        struct FolderAccumulator {
            var name: String
            var innerPath: String
            var rawArchivePath: String?
            var hasExplicitHeader: Bool
            var totalBytes: Int64
            var latestModified: Date?
        }

        var foldersByFoldKey: [String: FolderAccumulator] = [:]
        var filesByFoldKey: [String: ArchiveVirtualNode] = [:]
        var orderedFoldKeys: [String] = []

        for entry in entries {
            guard entry.kind != .unsupported else { continue }
            guard let comps = safeEntryComponents(rawPath: entry.rawPath, limits: limits) else { continue }
            if comps.isEmpty {
                // "." or "./" root directory entry in `tar -cf out.tar .`.
                continue
            }
            guard isSafeArchiveLink(entryComponents: comps, kind: entry.kind, linkTarget: entry.linkTarget, limits: limits) else {
                continue
            }
            guard comps.count > depth else { continue }

            // Match ancestor prefix using APFS case/canonical folding so drilling into synthesized folders
            // with mixed-case headers never orphans children.
            var matchesPrefix = true
            for i in 0..<depth {
                if ArchiveSafetyRules.asciiFold(comps[i]) != foldedPrefix[i] {
                    matchesPrefix = false
                    break
                }
            }
            guard matchesPrefix else { continue }

            let childName = comps[depth]
            let foldKey = ArchiveSafetyRules.asciiFold(childName)
            let canonicalPrefix = prefixComponents + [childName]
            let childInnerPath = canonicalPrefix.joined(separator: "/")
            let isDirectChild = (comps.count == depth + 1)
            let isDirectoryEntry = entry.kind == .directory || entry.rawPath.hasSuffix("/")

            if !isDirectChild || isDirectoryEntry {
                // Either an explicit directory at this level or an implicit parent of a deeper entry.
                let addBytes: Int64 = (!isDirectChild && entry.kind == .regular && entry.size > 0) ? entry.size : 0
                if var existing = foldersByFoldKey[foldKey] {
                    if isDirectChild && !existing.hasExplicitHeader {
                        existing.name = childName
                        existing.innerPath = (prefixComponents + [childName]).joined(separator: "/")
                        existing.rawArchivePath = entry.rawPath
                        existing.hasExplicitHeader = true
                    }
                    if addBytes > 0 {
                        let (sum, overflow) = existing.totalBytes.addingReportingOverflow(addBytes)
                        existing.totalBytes = overflow ? Int64.max : sum
                    }
                    if let m = entry.modified {
                        if let prev = existing.latestModified {
                            if m > prev { existing.latestModified = m }
                        } else {
                            existing.latestModified = m
                        }
                    }
                    foldersByFoldKey[foldKey] = existing
                } else {
                    if filesByFoldKey[foldKey] != nil {
                        filesByFoldKey.removeValue(forKey: foldKey)
                    } else {
                        orderedFoldKeys.append(foldKey)
                    }
                    foldersByFoldKey[foldKey] = FolderAccumulator(
                        name: childName,
                        innerPath: childInnerPath,
                        rawArchivePath: isDirectChild ? entry.rawPath : nil,
                        hasExplicitHeader: isDirectChild,
                        totalBytes: addBytes,
                        latestModified: entry.modified
                    )
                }
            } else {
                // Direct leaf (regular file, symlink, or hardlink).
                // If a folder already occupies this folded key, keep the folder so descendants remain reachable.
                guard foldersByFoldKey[foldKey] == nil else { continue }
                let clampedSize = max(0, entry.size)
                let node = ArchiveVirtualNode(
                    name: childName,
                    innerPath: childInnerPath,
                    rawArchivePath: entry.rawPath,
                    isDirectory: false,
                    isSymlink: entry.kind == .symlink,
                    size: clampedSize,
                    modified: entry.modified ?? defaultDate,
                    isHidden: isHiddenEntryName(childName)
                )
                if filesByFoldKey[foldKey] == nil {
                    orderedFoldKeys.append(foldKey)
                }
                filesByFoldKey[foldKey] = node
            }
        }

        var result: [ArchiveVirtualNode] = []
        result.reserveCapacity(orderedFoldKeys.count)
        for key in orderedFoldKeys {
            if let folder = foldersByFoldKey[key] {
                result.append(ArchiveVirtualNode(
                    name: folder.name,
                    innerPath: folder.innerPath,
                    rawArchivePath: folder.rawArchivePath,
                    isDirectory: true,
                    isSymlink: false,
                    size: folder.totalBytes,
                    modified: folder.latestModified ?? defaultDate,
                    isHidden: isHiddenEntryName(folder.name)
                ))
            } else if let file = filesByFoldKey[key] {
                result.append(file)
            }
        }
        return result
    }

    /// Converts virtual nodes into compact `DirectoryEntry` values sharing one `parentPath` allocation.
    static func directoryEntries(
        from nodes: [ArchiveVirtualNode],
        archivePath: String,
        innerPath: String
    ) -> [DirectoryEntry] {
        let joinParent = virtualParentJoinPrefix(archivePath: archivePath, innerPath: innerPath)
        var interner = ExtensionInterner()
        var out: [DirectoryEntry] = []
        out.reserveCapacity(nodes.count)
        for node in nodes {
            let kind: DirectoryEntry.Kind
            if node.isDirectory {
                kind = .directory
            } else if node.isSymlink {
                kind = .symlink
            } else {
                kind = .file
            }
            let rawExt = node.isDirectory ? "" : DirectoryEntry.rawExtension(of: node.name)
            let internedExt = interner.intern(rawExt)
            let entry = DirectoryEntry(
                name: node.name,
                parentPath: joinParent,
                internedExt: internedExt,
                kind: kind,
                isPackage: false,
                isHidden: node.isHidden,
                size: node.size,
                modified: node.modified,
                created: node.modified,
                volumeID: 0
            )
            out.append(entry)
        }
        return out
    }

    static func isHiddenEntryName(_ name: String) -> Bool {
        name.hasPrefix(".") || name == "__MACOSX"
    }

    // MARK: - Navigation & Breadcrumb Rules

    /// Computes the parent `PaneLocation` and the child name to reselect on `⌘↑` (`goUp`).
    /// - `"sub/dir"` inside `a.zip` -> `"sub"` inside `a.zip` (reselects `"dir"`).
    /// - `"sub"` inside `a.zip` -> `""` root of `a.zip` (reselects `"sub"`).
    /// - `""` root of `/path/to/a.zip` -> `.disk("/path/to")` (reselects `"a.zip"`).
    static func parentNavigation(from location: PaneLocation) -> (destination: PaneLocation, childToSelect: String)? {
        switch location {
        case .disk(let path):
            let ns = path as NSString
            let parent = ns.deletingLastPathComponent
            guard !parent.isEmpty, parent != path else { return nil }
            let child = ns.lastPathComponent
            guard !child.isEmpty else { return nil }
            return (.disk(parent), child)

        case .archive(let archivePath, let innerPath):
            let cleanInner = normalizeInnerPath(innerPath) ?? ""
            if cleanInner.isEmpty {
                let ns = archivePath as NSString
                let parentDisk = ns.deletingLastPathComponent
                let archiveName = ns.lastPathComponent
                guard !parentDisk.isEmpty, parentDisk != archivePath, !archiveName.isEmpty else { return nil }
                return (.disk(parentDisk), archiveName)
            }
            let parts = cleanInner.split(separator: "/").map(String.init)
            guard let child = parts.last else { return nil }
            let parentInner = parts.dropLast().joined(separator: "/")
            return (.archive(archivePath: archivePath, innerPath: parentInner), child)
        }
    }

    /// Breadcrumb segments for `LocationBarView`: disk segments up to the archive's parent folder, then the archive
    /// root segment, then each inner directory segment.
    static func locationBarSegments(
        archivePath: String,
        innerPath: String,
        rootName: String
    ) -> [BrowserPath.Segment] {
        let parentDisk = (archivePath as NSString).deletingLastPathComponent
        var segments = BrowserPath.segments(of: parentDisk.isEmpty ? "/" : parentDisk, rootName: rootName)
        let archiveName = (archivePath as NSString).lastPathComponent
        if !archiveName.isEmpty {
            segments.append(BrowserPath.Segment(
                name: archiveName,
                path: encodeLocation(.archive(archivePath: archivePath, innerPath: ""))
            ))
        }
        let cleanInner = normalizeInnerPath(innerPath) ?? ""
        if !cleanInner.isEmpty {
            var running = ""
            for part in cleanInner.split(separator: "/") {
                let name = String(part)
                running = running.isEmpty ? name : running + "/" + name
                segments.append(BrowserPath.Segment(
                    name: name,
                    path: encodeLocation(.archive(archivePath: archivePath, innerPath: running))
                ))
            }
        }
        return segments
    }

    /// Resolves what the user typed in `LocationBarView` while viewing `currentPath` (which may be a disk path or
    /// an archive virtual path).
    static func resolveTypedLocation(typed: String, current: String, home: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return current }
        if trimmed.hasPrefix(archiveScheme), decodeLocation(trimmed) != nil {
            return trimmed
        }
        if trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/") {
            let resolvedDisk = BrowserPath.resolve(typed: trimmed, current: home, home: home)
            if isBrowsableArchive(path: resolvedDisk) {
                return encodeLocation(.archive(archivePath: resolvedDisk, innerPath: ""))
            }
            return resolvedDisk
        }
        if let archiveLoc = parseArchiveVirtualPath(current) {
            var stack = archiveLoc.innerPath.isEmpty
                ? [String]()
                : archiveLoc.innerPath.split(separator: "/").map(String.init)
            var climbedOutOfArchive = false
            var remainingAfterExit: [String] = []
            for part in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
                if climbedOutOfArchive {
                    remainingAfterExit.append(String(part))
                    continue
                }
                if part == "." { continue }
                if part == ".." {
                    if stack.isEmpty {
                        climbedOutOfArchive = true
                    } else {
                        stack.removeLast()
                    }
                } else {
                    stack.append(String(part))
                }
            }
            if climbedOutOfArchive {
                let parentDisk = (archiveLoc.archivePath as NSString).deletingLastPathComponent
                let rel = remainingAfterExit.joined(separator: "/")
                return BrowserPath.resolve(typed: rel, current: parentDisk.isEmpty ? "/" : parentDisk, home: home)
            }
            let nextInner = stack.joined(separator: "/")
            if let safeInner = normalizeInnerPath(nextInner) {
                return encodeLocation(.archive(archivePath: archiveLoc.archivePath, innerPath: safeInner))
            }
            return current
        }
        return BrowserPath.resolve(typed: trimmed, current: current, home: home)
    }

    // MARK: - Extraction Pattern & Preview Cache LRU Rules

    /// Escapes `fnmatch` glob metacharacters (`\`, `*`, `?`, `[`, `]`) in an archive member path so `/usr/bin/bsdtar`
    /// extracts that exact entry instead of interpreting `[1]` or `*` as a wildcard pattern.
    static func bsdtarGlobEscape(_ rawPath: String) -> String {
        var out = ""
        out.reserveCapacity(rawPath.count + 4)
        for ch in rawPath {
            switch ch {
            case "\\", "*", "?", "[", "]":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    /// Finds the exact header path(s) inside `toc` corresponding to `innerPath` (handling `./`-prefixed tar archives
    /// and case/canonical spelling differences) and verifies that extracting `innerPath` will not cross unsafe links.
    struct ExtractionMatch: Sendable, Equatable {
        var pattern: String
        var stagedRelativePath: String
        var isDirectory: Bool
        var declaredBytes: Int64
    }

    static func resolveExtractionMatch(
        in toc: [ArchiveTOCEntry],
        innerPath: String,
        limits: ArchiveSafetyRules.Limits = .proposed
    ) -> ExtractionMatch? {
        guard let cleanInner = normalizeInnerPath(innerPath, limits: limits), !cleanInner.isEmpty else {
            return nil
        }
        let targetComponents = cleanInner.split(separator: "/").map(String.init)
        let targetFolded = targetComponents.map(ArchiveSafetyRules.asciiFold)

        var exactFileEntry: (rawPath: String, cleanComponents: [String], size: Int64)?
        var explicitDirRawPath: String?
        var explicitDirComponents: [String]?
        var hasDirectoryDescendants = false
        var descendantRawPrefix: String?
        var totalDirectoryBytes: Int64 = 0

        for entry in toc {
            guard entry.kind != .unsupported else { continue }
            guard let comps = safeEntryComponents(rawPath: entry.rawPath, limits: limits), !comps.isEmpty else {
                continue
            }
            guard comps.count >= targetFolded.count else { continue }

            var matches = true
            for i in 0..<targetFolded.count {
                if ArchiveSafetyRules.asciiFold(comps[i]) != targetFolded[i] {
                    matches = false
                    break
                }
            }
            guard matches else { continue }

            // Refuse outright if the requested entry or any descendant inside a requested folder is an unsafe link.
            guard isSafeArchiveLink(entryComponents: comps, kind: entry.kind, linkTarget: entry.linkTarget, limits: limits) else {
                return nil
            }

            if comps.count == targetFolded.count {
                if entry.kind == .directory || entry.rawPath.hasSuffix("/") {
                    explicitDirRawPath = entry.rawPath
                    explicitDirComponents = comps
                } else {
                    exactFileEntry = (entry.rawPath, comps, max(0, entry.size))
                }
            } else {
                hasDirectoryDescendants = true
                if explicitDirComponents == nil {
                    explicitDirComponents = Array(comps.prefix(targetFolded.count))
                }
                if descendantRawPrefix == nil {
                    descendantRawPrefix = rawPrefix(of: entry.rawPath, componentCount: targetFolded.count)
                }
                if entry.kind == .regular, entry.size > 0 {
                    let (sum, overflow) = totalDirectoryBytes.addingReportingOverflow(entry.size)
                    totalDirectoryBytes = overflow ? Int64.max : sum
                }
            }
        }

        if explicitDirRawPath != nil || hasDirectoryDescendants {
            let canonicalRel = (explicitDirComponents ?? targetComponents).joined(separator: "/")
            let rawDir: String
            if let explicit = explicitDirRawPath {
                var trimmed = explicit
                while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
                rawDir = trimmed
            } else if let prefix = descendantRawPrefix {
                rawDir = prefix
            } else {
                rawDir = canonicalRel
            }
            return ExtractionMatch(
                pattern: rawDir,
                stagedRelativePath: canonicalRel,
                isDirectory: true,
                declaredBytes: totalDirectoryBytes
            )
        }

        if let file = exactFileEntry {
            return ExtractionMatch(
                pattern: file.rawPath,
                stagedRelativePath: file.cleanComponents.joined(separator: "/"),
                isDirectory: false,
                declaredBytes: file.size
            )
        }

        return nil
    }

    /// Preserves any leading `./` prefix from `rawPath` up to `componentCount` logical components so `bsdtar` matches
    /// `./sub` in a `./`-prefixed tar archive when no explicit `./sub/` directory header was recorded.
    private static func rawPrefix(of rawPath: String, componentCount: Int) -> String {
        guard componentCount > 0 else { return "" }
        let hasDotSlash = rawPath.hasPrefix("./")
        var collected: [String] = []
        for part in rawPath.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            collected.append(String(part))
            if collected.count == componentCount { break }
        }
        let joined = collected.joined(separator: "/")
        return hasDotSlash ? "./" + joined : joined
    }

    // MARK: - Preview Temp Cache Eviction Rules

    struct PreviewCacheRecord: Sendable, Equatable {
        var key: String
        var tick: UInt64
        var bytes: Int64
    }

    /// Chooses the oldest preview temp entries (lowest `tick`) to evict when either the file count exceeds `maxFiles`
    /// or total extracted bytes exceed `maxBytes`. Evicts down to 90 % of `maxBytes` when byte-pressured so repeated
    /// Quick Look previews do not thrash one file at a time.
    static func previewEvictionVictims(
        records: [PreviewCacheRecord],
        maxFiles: Int = 64,
        maxBytes: Int64 = 256 * 1024 * 1024
    ) -> [String] {
        guard !records.isEmpty else { return [] }
        let safeMaxFiles = max(1, maxFiles)
        let safeMaxBytes = max(1, maxBytes)
        var totalBytes: Int64 = 0
        for r in records where r.bytes > 0 {
            let (sum, overflow) = totalBytes.addingReportingOverflow(r.bytes)
            totalBytes = overflow ? Int64.max : sum
        }

        let overCount = records.count > safeMaxFiles
        let overBytes = totalBytes > safeMaxBytes
        guard overCount || overBytes else { return [] }

        let targetBytes = overBytes ? (safeMaxBytes * 9) / 10 : safeMaxBytes
        let sorted = records.sorted { lhs, rhs in
            if lhs.tick != rhs.tick { return lhs.tick < rhs.tick }
            return lhs.key < rhs.key
        }

        var remainingCount = records.count
        var remainingBytes = totalBytes
        var victims: [String] = []
        // Always keep at least the single newest entry (`remainingCount > 1`) unless `maxFiles == 0`.
        for item in sorted {
            if remainingCount <= safeMaxFiles && remainingBytes <= targetBytes {
                break
            }
            guard remainingCount > 1 else { break }
            victims.append(item.key)
            remainingCount -= 1
            remainingBytes = max(0, remainingBytes - max(0, item.bytes))
        }
        return victims
    }
}
