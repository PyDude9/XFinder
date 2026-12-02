import Foundation

/// XF-T42-W5b — Pure Folder Auto-Organizer rule model, starter presets, template expansion, and zero-overwrite
/// dry-run planner. Foundation-only (symlinked into `XFinderLogicTests`); disk reads and `FileOperationQueue`
/// execution live in `FolderOrganizerStore.swift`.
enum OrganizerAction: Codable, Equatable, Hashable, Sendable {
    /// Moves matching entries into a relative subfolder under their current parent directory.
    /// Supports `{year}`, `{month}`, and `{ext}` placeholders derived from the entry's modification date / extension.
    case moveToSubfolder(String)
    /// Moves matching entries to the macOS Trash (never permanent deletion).
    case moveToTrash

    private enum CodingKeys: String, CodingKey {
        case type
        case subfolder
    }

    private enum ActionKind: String, Codable {
        case moveToSubfolder
        case moveToTrash
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(ActionKind.self, forKey: .type)
        switch kind {
        case .moveToSubfolder:
            let subfolder = try container.decode(String.self, forKey: .subfolder)
            self = .moveToSubfolder(subfolder)
        case .moveToTrash:
            self = .moveToTrash
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .moveToSubfolder(let subfolder):
            try container.encode(ActionKind.moveToSubfolder, forKey: .type)
            try container.encode(subfolder, forKey: .subfolder)
        case .moveToTrash:
            try container.encode(ActionKind.moveToTrash, forKey: .type)
        }
    }
}

struct OrganizerRule: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var isEnabled: Bool
    /// Case-insensitive file extensions without leading dot (e.g. `["jpg", "png"]`). Empty = any extension.
    var extensions: [String]
    /// Case- and diacritic-insensitive substring matched against the entry name. Empty = no substring filter.
    var nameContains: String
    /// Optional case-insensitive regular expression matched against the entry name.
    var regexPattern: String?
    /// Minimum logical file size in bytes (inclusive).
    var minSizeBytes: Int64?
    /// Maximum logical file size in bytes (inclusive).
    var maxSizeBytes: Int64?
    /// Matches entries whose modification date is at least `olderThanDays * 86_400` seconds before `now`.
    var olderThanDays: Int?
    /// Plain directories are skipped unless a rule explicitly opts in (`false` for all built-in presets).
    var matchDirectories: Bool
    var action: OrganizerAction
    var isBuiltIn: Bool

    init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        extensions: [String] = [],
        nameContains: String = "",
        regexPattern: String? = nil,
        minSizeBytes: Int64? = nil,
        maxSizeBytes: Int64? = nil,
        olderThanDays: Int? = nil,
        matchDirectories: Bool = false,
        action: OrganizerAction,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.extensions = Self.normalizeExtensions(extensions)
        self.nameContains = nameContains
        self.regexPattern = regexPattern
        self.minSizeBytes = minSizeBytes
        self.maxSizeBytes = maxSizeBytes
        self.olderThanDays = olderThanDays
        self.matchDirectories = matchDirectories
        self.action = action
        self.isBuiltIn = isBuiltIn
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, isEnabled, extensions, nameContains, regexPattern
        case minSizeBytes, maxSizeBytes, olderThanDays, matchDirectories, action, isBuiltIn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        let rawExts = try c.decodeIfPresent([String].self, forKey: .extensions) ?? []
        self.extensions = Self.normalizeExtensions(rawExts)
        self.nameContains = try c.decodeIfPresent(String.self, forKey: .nameContains) ?? ""
        self.regexPattern = try c.decodeIfPresent(String.self, forKey: .regexPattern)
        self.minSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .minSizeBytes)
        self.maxSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .maxSizeBytes)
        self.olderThanDays = try c.decodeIfPresent(Int.self, forKey: .olderThanDays)
        self.matchDirectories = try c.decodeIfPresent(Bool.self, forKey: .matchDirectories) ?? false
        self.action = try c.decode(OrganizerAction.self, forKey: .action)
        self.isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
    }

    /// True only when at least one narrowing condition is configured — prevents an empty rule from moving an entire folder.
    var hasCondition: Bool {
        if !extensions.isEmpty { return true }
        if !nameContains.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let regexPattern, !regexPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if minSizeBytes != nil || maxSizeBytes != nil || olderThanDays != nil { return true }
        return false
    }

    static func normalizeExtensions(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in raw {
            let cleaned = item
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            guard !cleaned.isEmpty, !cleaned.contains("/"), !cleaned.contains("\\") else { continue }
            if seen.insert(cleaned).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    static func parseExtensionsCSV(_ csv: String) -> [String] {
        let parts = csv.split { $0 == "," || $0 == ";" || $0 == " " || $0 == "\t" }.map(String.init)
        return normalizeExtensions(parts)
    }
}

enum OrganizeSkipReason: String, Codable, Equatable, Sendable {
    case hiddenOrTemp
    case directory
    case unsupportedKind
    case noMatchingRule
    case unsafeDestination
}

struct OrganizeStep: Equatable, Identifiable, Sendable {
    var id: String { sourcePath }
    let sourcePath: String
    let sourceName: String
    let ruleID: UUID
    let ruleName: String
    let action: OrganizerAction
    /// Concrete destination path on disk for `.moveToSubfolder`, or `""` for `.moveToTrash`.
    let resolvedTargetPath: String
    /// True when the destination already held a file with the same name (on disk or earlier in the same plan)
    /// and this step was suffixed to `name (2).ext`, `name (3).ext`, etc.
    let conflictRenamed: Bool

    var targetFolderPath: String? {
        guard case .moveToSubfolder = action, !resolvedTargetPath.isEmpty else { return nil }
        return (resolvedTargetPath as NSString).deletingLastPathComponent
    }

    var targetDisplayName: String {
        guard !resolvedTargetPath.isEmpty else { return "" }
        return (resolvedTargetPath as NSString).lastPathComponent
    }
}

struct OrganizeSkippedItem: Equatable, Identifiable, Sendable {
    var id: String { sourcePath }
    let sourcePath: String
    let sourceName: String
    let reason: OrganizeSkipReason
}

struct OrganizePlan: Equatable, Sendable {
    let steps: [OrganizeStep]
    let skipped: [OrganizeSkippedItem]

    var moveCount: Int {
        steps.reduce(0) { acc, step in
            if case .moveToSubfolder = step.action { return acc + 1 }
            return acc
        }
    }

    var trashCount: Int {
        steps.reduce(0) { acc, step in
            if case .moveToTrash = step.action { return acc + 1 }
            return acc
        }
    }

    var conflictRenameCount: Int {
        steps.reduce(0) { $0 + ($1.conflictRenamed ? 1 : 0) }
    }
}

enum FolderOrganizerRules {

    /// Background auto-organization MUST default to OFF (manual Dry-Run Preview + Apply only).
    static let defaultAutoRunEnabled = false

    /// Deterministic UUIDs for starter presets so resetting or reloading preserves stable identities.
    static let starterPresets: [OrganizerRule] = [
        OrganizerRule(
            id: UUID(uuidString: "7F4205B0-0001-4000-8000-000000000001")!,
            name: "Ảnh chụp màn hình",
            isEnabled: true,
            extensions: ["png", "jpg", "jpeg", "heic", "webp"],
            regexPattern: "^(Screen\\s*Shot|Screenshot|CleanShot|Ảnh\\s*(chụp\\s*)?màn\\s*hình)([\\s_.-]|$)",
            action: .moveToSubfolder("Screenshots"),
            isBuiltIn: true
        ),
        OrganizerRule(
            id: UUID(uuidString: "7F4205B0-0002-4000-8000-000000000002")!,
            name: "Hình ảnh",
            isEnabled: true,
            extensions: ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg", "raw", "cr2", "dng"],
            action: .moveToSubfolder("Images"),
            isBuiltIn: true
        ),
        OrganizerRule(
            id: UUID(uuidString: "7F4205B0-0003-4000-8000-000000000003")!,
            name: "Tệp nén",
            isEnabled: true,
            extensions: ["zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar"],
            action: .moveToSubfolder("Archives"),
            isBuiltIn: true
        ),
        OrganizerRule(
            id: UUID(uuidString: "7F4205B0-0004-4000-8000-000000000004")!,
            name: "Bộ cài đặt",
            isEnabled: true,
            extensions: ["dmg", "pkg", "mpkg", "iso"],
            action: .moveToSubfolder("Installers"),
            isBuiltIn: true
        ),
        OrganizerRule(
            id: UUID(uuidString: "7F4205B0-0005-4000-8000-000000000005")!,
            name: "Tài liệu",
            isEnabled: true,
            extensions: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "md", "rtf", "csv"],
            action: .moveToSubfolder("Documents"),
            isBuiltIn: true
        ),
        OrganizerRule(
            id: UUID(uuidString: "7F4205B0-0006-4000-8000-000000000006")!,
            name: "Bộ cài đặt cũ (> 30 ngày)",
            isEnabled: false,
            extensions: ["dmg", "pkg"],
            olderThanDays: 30,
            action: .moveToTrash,
            isBuiltIn: true
        ),
    ]

    // MARK: - Dry-Run Planner

    /// Pure planner producing concrete moves / trash steps and skipped entries.
    ///
    /// Safety invariants:
    /// 1. Never overwrites: tracks case-folded filenames already present in `existingNamesByFolder` AND filenames
    ///    claimed by earlier steps in the same `OrganizePlan`, suffixing `name (2).ext`, `name (3).ext`…
    /// 2. Never permanently deletes: `.moveToTrash` is the only removal action.
    /// 3. Always skips dotfiles/hidden items (`.DS_Store`, `.git`, `.xfinder-tmp-*`) and plain directories (unless a
    ///    rule explicitly sets `matchDirectories = true` AND the target folder does not nest inside or collide with it).
    static func plan(
        entries: [DirectoryEntry],
        rules: [OrganizerRule],
        now: Date = Date(),
        existingNamesByFolder: [String: Set<String>] = [:],
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> OrganizePlan {
        let compiledRules = rules.compactMap { CompiledRule(rule: $0) }

        // Seed case-folded occupied names per standardized folder path.
        var occupiedByFolder: [String: Set<String>] = [:]
        for (rawFolder, names) in existingNamesByFolder {
            let folderKey = foldPath(rawFolder)
            var foldedSet = occupiedByFolder[folderKey] ?? []
            for name in names {
                foldedSet.insert(foldFilename(name))
            }
            occupiedByFolder[folderKey] = foldedSet
        }

        // Track non-directory entries in each parent folder so a rule cannot use an existing regular file's path
        // as a destination subfolder (e.g. a file literally named "Images" with no extension).
        var nonDirectoryEntriesByParent: [String: Set<String>] = [:]
        for entry in entries where entry.kind != .directory || entry.isPackage {
            let parentKey = foldPath((entry.path as NSString).deletingLastPathComponent)
            nonDirectoryEntriesByParent[parentKey, default: []].insert(foldFilename(entry.name))
        }

        var steps: [OrganizeStep] = []
        var skipped: [OrganizeSkippedItem] = []
        steps.reserveCapacity(entries.count)

        for entry in entries {
            if isHiddenOrTemporary(entry) {
                skipped.append(OrganizeSkippedItem(
                    sourcePath: entry.path,
                    sourceName: entry.name,
                    reason: .hiddenOrTemp
                ))
                continue
            }

            if entry.kind == .symlink || entry.kind == .other {
                skipped.append(OrganizeSkippedItem(
                    sourcePath: entry.path,
                    sourceName: entry.name,
                    reason: .unsupportedKind
                ))
                continue
            }

            guard let matched = compiledRules.first(where: { $0.matches(entry: entry, now: now) }) else {
                let reason: OrganizeSkipReason = isSkippedAsDirectoryByDefault(entry) ? .directory : .noMatchingRule
                skipped.append(OrganizeSkippedItem(
                    sourcePath: entry.path,
                    sourceName: entry.name,
                    reason: reason
                ))
                continue
            }

            switch matched.rule.action {
            case .moveToTrash:
                steps.append(OrganizeStep(
                    sourcePath: entry.path,
                    sourceName: entry.name,
                    ruleID: matched.rule.id,
                    ruleName: matched.rule.name,
                    action: .moveToTrash,
                    resolvedTargetPath: "",
                    conflictRenamed: false
                ))

            case .moveToSubfolder(let rawTemplate):
                let expanded = expandSubfolderTemplate(rawTemplate, for: entry, calendar: calendar)
                guard let relativeSubfolder = sanitizeRelativeSubfolder(expanded) else {
                    skipped.append(OrganizeSkippedItem(
                        sourcePath: entry.path,
                        sourceName: entry.name,
                        reason: .unsafeDestination
                    ))
                    continue
                }

                let parentPath = ((entry.path as NSString).deletingLastPathComponent as NSString).standardizingPath
                let targetFolder = (parentPath as NSString).appendingPathComponent(relativeSubfolder)
                let standardizedSource = (entry.path as NSString).standardizingPath
                let standardizedTargetFolder = (targetFolder as NSString).standardizingPath

                // Ensure target subfolder sits strictly beneath `parentPath` and never moves a directory into itself.
                guard isStrictlyInside(standardizedTargetFolder, ancestor: parentPath) else {
                    skipped.append(OrganizeSkippedItem(
                        sourcePath: entry.path,
                        sourceName: entry.name,
                        reason: .unsafeDestination
                    ))
                    continue
                }
                if entry.kind == .directory {
                    if standardizedTargetFolder == standardizedSource
                        || isStrictlyInside(standardizedTargetFolder, ancestor: standardizedSource) {
                        skipped.append(OrganizeSkippedItem(
                            sourcePath: entry.path,
                            sourceName: entry.name,
                            reason: .unsafeDestination
                        ))
                        continue
                    }
                }

                // Guard against a regular file occupying the first path segment of `relativeSubfolder`.
                if let firstSegment = relativeSubfolder.split(separator: "/").first {
                    let parentKey = foldPath(parentPath)
                    let segFolded = foldFilename(String(firstSegment))
                    // If the entry itself IS that file (e.g. a file named "Images" moving into "Images/Images"),
                    // `mkdir Images` would collide with the source file itself before moving.
                    if nonDirectoryEntriesByParent[parentKey]?.contains(segFolded) == true {
                        skipped.append(OrganizeSkippedItem(
                            sourcePath: entry.path,
                            sourceName: entry.name,
                            reason: .unsafeDestination
                        ))
                        continue
                    }
                }

                let folderKey = foldPath(standardizedTargetFolder)
                var occupied = occupiedByFolder[folderKey] ?? []
                let isDirName = entry.kind == .directory && !entry.isPackage
                let (resolvedName, wasRenamed) = resolveNonConflictingName(
                    for: entry.name,
                    isDirectory: isDirName,
                    occupiedFolded: occupied
                )
                occupied.insert(foldFilename(resolvedName))
                occupiedByFolder[folderKey] = occupied

                let finalPath = (standardizedTargetFolder as NSString).appendingPathComponent(resolvedName)
                steps.append(OrganizeStep(
                    sourcePath: entry.path,
                    sourceName: entry.name,
                    ruleID: matched.rule.id,
                    ruleName: matched.rule.name,
                    action: matched.rule.action,
                    resolvedTargetPath: finalPath,
                    conflictRenamed: wasRenamed
                ))
            }
        }

        return OrganizePlan(steps: steps, skipped: skipped)
    }

    // MARK: - Template & Naming Helpers

    /// Expands `{year}`, `{month}`, and `{ext}` tokens using the entry's modification timestamp and extension.
    static func expandSubfolderTemplate(
        _ template: String,
        for entry: DirectoryEntry,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> String {
        let comps = calendar.dateComponents([.year, .month], from: entry.modified)
        let year = String(format: "%04d", comps.year ?? 1970)
        let month = String(format: "%02d", min(max(comps.month ?? 1, 1), 12))
        let extToken = entry.ext.isEmpty ? "other" : entry.ext
        return template
            .replacingOccurrences(of: "{year}", with: year)
            .replacingOccurrences(of: "{month}", with: month)
            .replacingOccurrences(of: "{ext}", with: extToken)
    }

    /// Validates and normalizes a relative subfolder path. Rejects empty paths, leading `/` or `~`,
    /// `.` / `..` traversal segments, hidden `.` segments, colons, and NUL bytes.
    static func sanitizeRelativeSubfolder(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.contains("\\") else {
            return nil
        }
        let segments = trimmed
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !segments.isEmpty else { return nil }
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." || seg.hasPrefix(".") { return nil }
            if seg.contains(":") || seg.contains("\0") || seg.utf8.count > 255 { return nil }
        }
        return segments.joined(separator: "/")
    }

    /// Resolves `name` against `occupiedFolded` (case- & Unicode-canonical-folded names), returning `(name, false)`
    /// when free or `(name (2).ext, true)`, `(name (3).ext, true)`… when taken.
    static func resolveNonConflictingName(
        for name: String,
        isDirectory: Bool = false,
        occupiedFolded: Set<String>
    ) -> (name: String, renamed: Bool) {
        if !occupiedFolded.contains(foldFilename(name)) {
            return (name, false)
        }
        let (rawStem, ext) = splitStemAndExtension(name, isDirectory: isDirectory)
        let (baseStem, startIndex) = stripTrailingParenCounter(rawStem)
        var n = startIndex
        while true {
            let candidate = ext.isEmpty ? "\(baseStem) (\(n))" : "\(baseStem) (\(n)).\(ext)"
            if !occupiedFolded.contains(foldFilename(candidate)) {
                return (candidate, true)
            }
            n += 1
        }
    }

    /// Live-disk re-resolution helper used right at execution time if a sibling appeared after preview.
    static func resolveAvailableTargetPath(
        desiredPath: String,
        isDirectory: Bool,
        liveNamesInTargetFolder: Set<String>
    ) -> (path: String, renamed: Bool) {
        let folder = (desiredPath as NSString).deletingLastPathComponent
        let desiredName = (desiredPath as NSString).lastPathComponent
        let foldedLive = Set(liveNamesInTargetFolder.map(foldFilename))
        let (safeName, renamed) = resolveNonConflictingName(
            for: desiredName,
            isDirectory: isDirectory,
            occupiedFolded: foldedLive
        )
        return ((folder as NSString).appendingPathComponent(safeName), renamed)
    }

    // MARK: - Internal Helpers

    private static let compoundArchiveSuffixes = ["tar.gz", "tar.xz", "tar.bz2", "tar.zst"]

    private static func splitStemAndExtension(_ name: String, isDirectory: Bool) -> (stem: String, ext: String) {
        guard !isDirectory else { return (name, "") }
        let lower = name.lowercased()
        for compound in compoundArchiveSuffixes where lower.hasSuffix("." + compound) && name.count > compound.count + 1 {
            let cut = name.index(name.endIndex, offsetBy: -(compound.count + 1))
            return (String(name[..<cut]), String(name[name.index(after: cut)...]))
        }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return (name, "")
        }
        let ext = String(name[name.index(after: dot)...])
        guard !ext.isEmpty else { return (name, "") }
        return (String(name[..<dot]), ext)
    }

    /// Recognizes `<stem> (<digits>)` (>= 2) so colliding `report (2).pdf` advances cleanly to `report (3).pdf`.
    private static func stripTrailingParenCounter(_ stem: String) -> (base: String, next: Int) {
        guard stem.hasSuffix(")"),
              let openParen = stem.range(of: " (", options: .backwards) else {
            return (stem, 2)
        }
        let digitsStart = openParen.upperBound
        let digitsEnd = stem.index(before: stem.endIndex)
        guard digitsStart < digitsEnd else { return (stem, 2) }
        let digits = stem[digitsStart..<digitsEnd]
        guard digits.allSatisfy(\.isNumber), let parsed = Int(digits), parsed >= 2 else {
            return (stem, 2)
        }
        let prefix = String(stem[..<openParen.lowerBound])
        guard !prefix.isEmpty else { return (stem, 2) }
        return (prefix, parsed + 1)
    }

    static func foldFilename(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func foldPath(_ path: String) -> String {
        ((path as NSString).standardizingPath).precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func isStrictlyInside(_ path: String, ancestor: String) -> Bool {
        let pParts = (path as NSString).standardizingPath.split(separator: "/").map(String.init)
        let aParts = (ancestor as NSString).standardizingPath.split(separator: "/").map(String.init)
        guard aParts.count < pParts.count else { return false }
        return Array(pParts.prefix(aParts.count)) == aParts
    }

    private static func isHiddenOrTemporary(_ entry: DirectoryEntry) -> Bool {
        if entry.isHidden || entry.name.hasPrefix(".") { return true }
        let lower = entry.name.lowercased()
        if lower.contains(".xfinder-tmp-")
            || lower.contains(".xfinder-building-")
            || lower.contains(".xfinder-rename-") {
            return true
        }
        return false
    }

    private static func isSkippedAsDirectoryByDefault(_ entry: DirectoryEntry) -> Bool {
        guard entry.kind == .directory else { return false }
        if !entry.isPackage { return true }
        return entry.ext == "app" || entry.ext.isEmpty
    }

    private struct CompiledRule {
        let rule: OrganizerRule
        let extSet: Set<String>
        let foldedNameContains: String
        let regex: NSRegularExpression?
        let regexInvalid: Bool

        init?(rule: OrganizerRule) {
            guard rule.isEnabled, rule.hasCondition else { return nil }
            self.rule = rule
            self.extSet = Set(rule.extensions)
            let trimmedSub = rule.nameContains.trimmingCharacters(in: .whitespacesAndNewlines)
            self.foldedNameContains = trimmedSub.isEmpty ? "" : EntryRules.foldKey(trimmedSub)

            if let rawPattern = rule.regexPattern?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPattern.isEmpty {
                if let compiled = try? NSRegularExpression(pattern: rawPattern, options: [.caseInsensitive]) {
                    self.regex = compiled
                    self.regexInvalid = false
                } else {
                    self.regex = nil
                    self.regexInvalid = true
                }
            } else {
                self.regex = nil
                self.regexInvalid = false
            }
        }

        func matches(entry: DirectoryEntry, now: Date) -> Bool {
            if regexInvalid { return false }

            // Directory & package gate:
            if entry.kind == .directory {
                if entry.isPackage {
                    let ext = entry.ext
                    guard !ext.isEmpty else { return false }
                    if ext == "app" {
                        guard extSet.contains("app") else { return false }
                    } else if !rule.matchDirectories && !extSet.contains(ext) {
                        return false
                    }
                } else {
                    guard rule.matchDirectories else { return false }
                }
            }

            if !extSet.isEmpty {
                guard extSet.contains(entry.ext) else { return false }
            }

            if !foldedNameContains.isEmpty {
                guard EntryRules.foldKey(entry.name).contains(foldedNameContains) else { return false }
            }

            if let regex {
                let nsRange = NSRange(entry.name.startIndex..<entry.name.endIndex, in: entry.name)
                guard regex.firstMatch(in: entry.name, options: [], range: nsRange) != nil else { return false }
            }

            if let minSize = rule.minSizeBytes {
                guard entry.size >= 0, entry.size >= minSize else { return false }
            }

            if let maxSize = rule.maxSizeBytes {
                guard entry.size >= 0, entry.size <= maxSize else { return false }
            }

            if let days = rule.olderThanDays {
                let minAge = Double(max(0, days)) * 86_400.0
                guard now.timeIntervalSince(entry.modified) >= minAge else { return false }
            }

            return true
        }
    }
}
