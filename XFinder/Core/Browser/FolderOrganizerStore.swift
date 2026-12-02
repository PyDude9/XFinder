import Foundation
import Observation

/// XF-T42-W5b — Persists `OrganizerRule` presets and custom rules in
/// `~/Library/Application Support/XFinder/organizer-rules.json` (zero background timers; manual preview + apply by
/// default) and executes approved `OrganizePlan` passes through `FileOperationQueue.shared` so `UndoJournal` (`⌘Z`)
/// can undo the organization pass cleanly.
@MainActor
@Observable
final class FolderOrganizerStore {
    static let shared = FolderOrganizerStore()

    nonisolated static let defaultRulesURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base
            .appendingPathComponent("XFinder", isDirectory: true)
            .appendingPathComponent("organizer-rules.json", isDirectory: false)
    }()

    private nonisolated static let ioQueue = DispatchQueue(label: "com.xfinder.browser.organizer-rules-io", qos: .utility)

    struct StoredPayload: Codable, Equatable, Sendable {
        var version: Int = 1
        var autoRunEnabled: Bool = FolderOrganizerRules.defaultAutoRunEnabled
        var rules: [OrganizerRule]
    }

    enum RuleInputError: Error, Equatable, Sendable {
        case emptyExtensions
        case invalidSubfolder

        var messageKey: String {
            switch self {
            case .emptyExtensions:
                return "Nhập ít nhất một phần mở rộng tệp (ví dụ: pdf, docx)."
            case .invalidSubfolder:
                return "Tên thư mục con không hợp lệ (không dùng đường dẫn tuyệt đối hoặc ..)."
            }
        }
    }

    enum ApplyError: Error, Equatable, Sendable {
        case nothingToApply
        case folderNotWritable
        case executionFailed(String)

        var messageKey: String {
            switch self {
            case .nothingToApply:
                return "Không có tệp nào cần dọn."
            case .folderNotWritable:
                return "Không có quyền ghi vào thư mục này."
            case .executionFailed(let key):
                return key
            }
        }
    }

    struct ApplyResult: Equatable, Sendable {
        let jobIDs: [UUID]
        let movedCount: Int
        let trashedCount: Int
        let conflictRenamedCount: Int
        let skippedSubfoldersCount: Int
    }

    struct FolderSnapshot: Sendable {
        let folderPath: String
        let isWritable: Bool
        let entries: [DirectoryEntry]
        var existingNamesByFolder: [String: Set<String>]
    }

    private let storageURL: URL
    private(set) var rules: [OrganizerRule]
    private(set) var autoRunEnabled: Bool

    init(storageURL: URL = FolderOrganizerStore.defaultRulesURL) {
        self.storageURL = storageURL
        if let loaded = Self.loadFromDisk(url: storageURL) {
            self.rules = loaded.rules
            self.autoRunEnabled = loaded.autoRunEnabled
        } else {
            let defaults = StoredPayload(
                version: 1,
                autoRunEnabled: FolderOrganizerRules.defaultAutoRunEnabled,
                rules: FolderOrganizerRules.starterPresets
            )
            self.rules = defaults.rules
            self.autoRunEnabled = defaults.autoRunEnabled
            Self.saveToDisk(defaults, url: storageURL)
        }
    }

    // MARK: - Rule Mutations

    func setRuleEnabled(id: UUID, _ isEnabled: Bool) {
        guard let idx = rules.firstIndex(where: { $0.id == id }), rules[idx].isEnabled != isEnabled else { return }
        rules[idx].isEnabled = isEnabled
        persist()
    }

    @discardableResult
    func addCustomExtensionRule(
        name: String,
        extensionsCSV: String,
        subfolderTemplate: String
    ) -> Result<OrganizerRule, RuleInputError> {
        let exts = OrganizerRule.parseExtensionsCSV(extensionsCSV)
        guard !exts.isEmpty else {
            return .failure(.emptyExtensions)
        }
        guard let cleanSubfolder = FolderOrganizerRules.sanitizeRelativeSubfolder(subfolderTemplate) else {
            return .failure(.invalidSubfolder)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? cleanSubfolder : trimmedName
        let rule = OrganizerRule(
            name: displayName,
            isEnabled: true,
            extensions: exts,
            action: .moveToSubfolder(cleanSubfolder),
            isBuiltIn: false
        )
        // Place user-defined custom rules ahead of generic built-in presets so specific extension rules win first.
        if let firstBuiltIn = rules.firstIndex(where: \.isBuiltIn) {
            rules.insert(rule, at: firstBuiltIn)
        } else {
            rules.append(rule)
        }
        persist()
        return .success(rule)
    }

    func removeRule(id: UUID) {
        let before = rules.count
        rules.removeAll { $0.id == id }
        if rules.count != before {
            persist()
        }
    }

    func resetToDefaults() {
        rules = FolderOrganizerRules.starterPresets
        autoRunEnabled = FolderOrganizerRules.defaultAutoRunEnabled
        persist()
    }

    // MARK: - Off-Main Snapshot Reading

    nonisolated static func readFolderSnapshot(
        folderPath: String,
        rules: [OrganizerRule],
        calendar: Calendar = .current
    ) -> Result<FolderSnapshot, DirectoryReadError> {
        let standardized = (folderPath as NSString).standardizingPath
        switch DirectoryReader.list(standardized) {
        case .failure(let error):
            return .failure(error)
        case .success(let entries):
            let writable = FileManager.default.isWritableFile(atPath: standardized)
            let candidateFolders = candidateTargetFolders(
                parentPath: standardized,
                entries: entries,
                rules: rules,
                calendar: calendar
            )
            var existingByFolder: [String: Set<String>] = [:]
            for folder in candidateFolders {
                if let names = BatchRenameRules.directoryNames(folder) {
                    existingByFolder[folder] = names
                }
            }
            return .success(FolderSnapshot(
                folderPath: standardized,
                isWritable: writable,
                entries: entries,
                existingNamesByFolder: existingByFolder
            ))
        }
    }

    nonisolated static func candidateTargetFolders(
        parentPath: String,
        entries: [DirectoryEntry],
        rules: [OrganizerRule],
        calendar: Calendar = .current
    ) -> Set<String> {
        var folders: Set<String> = []
        for rule in rules {
            guard case .moveToSubfolder(let template) = rule.action else { continue }
            if template.contains("{year}") || template.contains("{month}") || template.contains("{ext}") {
                for entry in entries {
                    let expanded = FolderOrganizerRules.expandSubfolderTemplate(template, for: entry, calendar: calendar)
                    if let clean = FolderOrganizerRules.sanitizeRelativeSubfolder(expanded) {
                        folders.insert(((parentPath as NSString).appendingPathComponent(clean) as NSString).standardizingPath)
                    }
                }
            } else if let clean = FolderOrganizerRules.sanitizeRelativeSubfolder(template) {
                folders.insert(((parentPath as NSString).appendingPathComponent(clean) as NSString).standardizingPath)
            }
        }
        return folders
    }

    // MARK: - Plan Execution via FileOperationQueue + UndoJournal

    func apply(
        plan: OrganizePlan,
        in folderPath: String,
        onFinished: (@MainActor () -> Void)? = nil
    ) -> Result<ApplyResult, ApplyError> {
        let standardizedRoot = (folderPath as NSString).standardizingPath
        guard !plan.steps.isEmpty else {
            return .failure(.nothingToApply)
        }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: standardizedRoot) else {
            return .failure(.folderNotWritable)
        }

        let liveSteps = plan.steps.filter { fm.fileExists(atPath: $0.sourcePath) }
        guard !liveSteps.isEmpty else {
            return .failure(.nothingToApply)
        }

        var moveSteps: [OrganizeStep] = []
        var trashSources: [String] = []
        for step in liveSteps {
            switch step.action {
            case .moveToSubfolder:
                if !step.resolvedTargetPath.isEmpty {
                    moveSteps.append(step)
                }
            case .moveToTrash:
                trashSources.append(step.sourcePath)
            }
        }

        // Ensure target subfolders exist and capture live sibling names right before moving.
        var destinationOrder: [String] = []
        var failedFolders: Set<String> = []
        var liveOccupiedByFolder: [String: Set<String>] = [:]

        for step in moveSteps {
            let destFolder = ((step.resolvedTargetPath as NSString).deletingLastPathComponent as NSString).standardizingPath
            if failedFolders.contains(destFolder) || liveOccupiedByFolder[destFolder] != nil {
                continue
            }
            do {
                try fm.createDirectory(atPath: destFolder, withIntermediateDirectories: true)
                let liveNames = BatchRenameRules.directoryNames(destFolder) ?? []
                liveOccupiedByFolder[destFolder] = Set(liveNames.map(FolderOrganizerRules.foldFilename))
                destinationOrder.append(destFolder)
            } catch {
                failedFolders.insert(destFolder)
            }
        }

        let rootVolID = DirectoryReader.volumeID(of: standardizedRoot)
        var queuedMovesByFolder: [String: [String]] = [:]
        var conflictRenamePairs: [(from: String, to: String)] = []
        var movedCount = 0
        var conflictRenamedCount = 0

        for step in moveSteps {
            let destFolder = ((step.resolvedTargetPath as NSString).deletingLastPathComponent as NSString).standardizingPath
            guard !failedFolders.contains(destFolder) else { continue }

            var occupied = liveOccupiedByFolder[destFolder] ?? []
            var isDirObjC: ObjCBool = false
            let exists = fm.fileExists(atPath: step.sourcePath, isDirectory: &isDirObjC)
            guard exists else { continue }
            let isPlainDir = isDirObjC.boolValue && (step.sourceName as NSString).pathExtension.isEmpty

            let sourceFolded = FolderOrganizerRules.foldFilename(step.sourceName)
            if !step.conflictRenamed && !occupied.contains(sourceFolded) {
                occupied.insert(sourceFolded)
                liveOccupiedByFolder[destFolder] = occupied
                queuedMovesByFolder[destFolder, default: []].append(step.sourcePath)
            } else {
                let (safeName, _) = FolderOrganizerRules.resolveNonConflictingName(
                    for: step.sourceName,
                    isDirectory: isPlainDir,
                    occupiedFolded: occupied
                )
                occupied.insert(FolderOrganizerRules.foldFilename(safeName))
                liveOccupiedByFolder[destFolder] = occupied
                let safeTargetPath = (destFolder as NSString).appendingPathComponent(safeName)

                let sameVolume = rootVolID != nil && rootVolID == DirectoryReader.volumeID(of: destFolder)
                if sameVolume {
                    conflictRenamePairs.append((from: step.sourcePath, to: safeTargetPath))
                } else {
                    queuedMovesByFolder[destFolder, default: []].append(step.sourcePath)
                }
            }
        }

        // 1. Conflict-renamed moves on the same volume run atomically with RENAME_EXCL (zero overwrite)
        //    and record into FileOperationQueue.shared's UndoJournal so ⌘Z restores both folder and original name.
        if !conflictRenamePairs.isEmpty {
            let outcome = BatchRenameRules.execute(conflictRenamePairs)
            if outcome.succeeded {
                let pairs = outcome.renamed.map { (from: $0.from, to: $0.to) }
                FileOperationQueue.shared.recordRenames(pairs)
                movedCount += pairs.count
                conflictRenamedCount += pairs.count
            } else if queuedMovesByFolder.isEmpty && trashSources.isEmpty {
                return .failure(.executionFailed("Không di chuyển được — ứng dụng không cho phép hoặc thiếu quyền."))
            }
        }

        // 2. Non-conflicting moves & Trash actions run through FileOperationQueue.shared (.move / .trash),
        //    which records each completed job in UndoJournal automatically.
        var enqueuedIDs: [UUID] = []
        for destFolder in destinationOrder {
            guard let sources = queuedMovesByFolder[destFolder], !sources.isEmpty else { continue }
            if let jobID = FileOperationQueue.shared.enqueue(.move, sources: sources, destination: destFolder) {
                enqueuedIDs.append(jobID)
                movedCount += sources.count
            }
        }

        var trashedCount = 0
        if !trashSources.isEmpty {
            if let jobID = FileOperationQueue.shared.enqueue(.trash, sources: trashSources, destination: nil) {
                enqueuedIDs.append(jobID)
                trashedCount = trashSources.count
            }
        }

        guard movedCount > 0 || trashedCount > 0 else {
            if let errKey = FileOperationQueue.shared.lastErrorKey {
                return .failure(.executionFailed(errKey))
            }
            return .failure(.nothingToApply)
        }

        if let lastJobID = enqueuedIDs.last {
            FileOperationQueue.shared.onJobComplete(lastJobID) { _ in
                onFinished?()
            }
        } else {
            onFinished?()
        }

        return .success(ApplyResult(
            jobIDs: enqueuedIDs,
            movedCount: movedCount,
            trashedCount: trashedCount,
            conflictRenamedCount: conflictRenamedCount,
            skippedSubfoldersCount: failedFolders.count
        ))
    }

    // MARK: - Persistence (Off Main)

    private func persist() {
        let snapshot = StoredPayload(version: 1, autoRunEnabled: autoRunEnabled, rules: rules)
        Self.saveToDisk(snapshot, url: storageURL)
    }

    private nonisolated static func loadFromDisk(url: URL) -> StoredPayload? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        if let payload = try? decoder.decode(StoredPayload.self, from: data), !payload.rules.isEmpty {
            return payload
        }
        if let bareRules = try? decoder.decode([OrganizerRule].self, from: data), !bareRules.isEmpty {
            return StoredPayload(
                version: 1,
                autoRunEnabled: FolderOrganizerRules.defaultAutoRunEnabled,
                rules: bareRules
            )
        }
        return nil
    }

    private nonisolated static func saveToDisk(_ payload: StoredPayload, url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        ioQueue.async {
            let parent = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
