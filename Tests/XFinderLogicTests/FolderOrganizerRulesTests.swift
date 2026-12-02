import XCTest
import Foundation

final class FolderOrganizerRulesTests: XCTestCase {

    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int = 12) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func makeEntry(
        name: String,
        parent: String = "/tmp/downloads",
        kind: DirectoryEntry.Kind = .file,
        isPackage: Bool = false,
        isHidden: Bool? = nil,
        size: Int64 = 1_024,
        modified: Date? = nil
    ) -> DirectoryEntry {
        let mod = modified ?? makeDate(year: 2026, month: 12, day: 2)
        let hidden = isHidden ?? name.hasPrefix(".")
        return DirectoryEntry(
            name: name,
            path: (parent as NSString).appendingPathComponent(name),
            kind: kind,
            isPackage: isPackage,
            isHidden: hidden,
            size: kind == .directory ? -1 : size,
            modified: mod,
            created: mod,
            volumeID: 1
        )
    }

    func testDefaultAutoRunIsOffAndStarterPresetsAreSafe() {
        XCTAssertFalse(FolderOrganizerRules.defaultAutoRunEnabled, "Background auto-run must default to OFF")
        let presets = FolderOrganizerRules.starterPresets
        XCTAssertFalse(presets.isEmpty)

        // None of the enabled-by-default starter presets may trash files out of the box.
        for preset in presets where preset.isEnabled {
            if case .moveToTrash = preset.action {
                XCTFail("Starter preset \(preset.name) must not moveToTrash by default")
            }
            XCTAssertTrue(preset.hasCondition)
            XCTAssertFalse(preset.matchDirectories)
        }
    }

    func testStarterPresetsRouteScreenshotsBeforeGenericImagesAndInstallersArchives() {
        let entries = [
            makeEntry(name: "Screenshot 2026-12-01 at 10.22.05.png"),
            makeEntry(name: "Ảnh màn hình 2026-12-01.png"),
            makeEntry(name: "Screenplay.png"),
            makeEntry(name: "archive.tar.gz"),
            makeEntry(name: "XFinder-1.2.dmg"),
            makeEntry(name: "Installer.pkg", kind: .directory, isPackage: true),
            makeEntry(name: "Notes.pdf"),
        ]

        let plan = FolderOrganizerRules.plan(
            entries: entries,
            rules: FolderOrganizerRules.starterPresets,
            now: makeDate(year: 2026, month: 12, day: 2),
            existingNamesByFolder: [:],
            calendar: utcCalendar
        )

        XCTAssertEqual(plan.steps.count, 7)
        let bySource = Dictionary(uniqueKeysWithValues: plan.steps.map { ($0.sourceName, $0) })
        XCTAssertEqual(bySource["Screenshot 2026-12-01 at 10.22.05.png"]?.resolvedTargetPath, "/tmp/downloads/Screenshots/Screenshot 2026-12-01 at 10.22.05.png")
        XCTAssertEqual(bySource["Ảnh màn hình 2026-12-01.png"]?.resolvedTargetPath, "/tmp/downloads/Screenshots/Ảnh màn hình 2026-12-01.png")
        XCTAssertEqual(bySource["Screenplay.png"]?.resolvedTargetPath, "/tmp/downloads/Images/Screenplay.png")
        XCTAssertEqual(bySource["archive.tar.gz"]?.resolvedTargetPath, "/tmp/downloads/Archives/archive.tar.gz")
        XCTAssertEqual(bySource["XFinder-1.2.dmg"]?.resolvedTargetPath, "/tmp/downloads/Installers/XFinder-1.2.dmg")
        XCTAssertEqual(bySource["Installer.pkg"]?.resolvedTargetPath, "/tmp/downloads/Installers/Installer.pkg")
        XCTAssertEqual(bySource["Notes.pdf"]?.resolvedTargetPath, "/tmp/downloads/Documents/Notes.pdf")
        XCTAssertTrue(plan.steps.allSatisfy { !$0.conflictRenamed })
    }

    func testConditionsMatchExtensionNameContainsRegexSizeAndAge() {
        let now = makeDate(year: 2026, month: 12, day: 2)
        let oldDate = makeDate(year: 2026, month: 10, day: 15) // 48 days old
        let freshDate = makeDate(year: 2026, month: 11, day: 25) // 7 days old

        let oldBigLog = makeEntry(name: "Báo_cáo_server_01.LOG", size: 5_000_000, modified: oldDate)
        let freshBigLog = makeEntry(name: "Báo_cáo_server_02.log", size: 5_000_000, modified: freshDate)
        let oldTinyLog = makeEntry(name: "Báo_cáo_server_03.log", size: 512, modified: oldDate)
        let oldHugeLog = makeEntry(name: "Báo_cáo_server_04.log", size: 50_000_000, modified: oldDate)

        let rule = OrganizerRule(
            name: "Old medium server logs",
            isEnabled: true,
            extensions: [".log"],
            nameContains: "bao_cao", // diacritic-insensitive match against "Báo_cáo"
            regexPattern: "server_\\d+\\.log$",
            minSizeBytes: 1_000_000,
            maxSizeBytes: 10_000_000,
            olderThanDays: 30,
            action: .moveToTrash
        )

        let plan = FolderOrganizerRules.plan(
            entries: [oldBigLog, freshBigLog, oldTinyLog, oldHugeLog],
            rules: [rule],
            now: now,
            existingNamesByFolder: [:],
            calendar: utcCalendar
        )

        XCTAssertEqual(plan.steps.map(\.sourceName), ["Báo_cáo_server_01.LOG"])
        XCTAssertEqual(plan.steps.first?.action, .moveToTrash)
        XCTAssertEqual(plan.steps.first?.resolvedTargetPath, "")
        XCTAssertEqual(plan.trashCount, 1)
        XCTAssertEqual(plan.moveCount, 0)
        XCTAssertEqual(plan.skipped.count, 3)
    }

    func testYearMonthAndExtTemplateExpansion() {
        let marchPhoto = makeEntry(
            name: "DSC0042.JPG",
            modified: makeDate(year: 2025, month: 3, day: 9)
        )
        let novArchive = makeEntry(
            name: "backup.zip",
            modified: makeDate(year: 2026, month: 11, day: 28)
        )
        let noExtNote = makeEntry(
            name: "README_RELEASE",
            modified: makeDate(year: 2026, month: 1, day: 5)
        )

        let templateRule = OrganizerRule(
            name: "By date and ext",
            isEnabled: true,
            nameContains: "",
            minSizeBytes: 0,
            action: .moveToSubfolder("Sorted/{year}/{month}/{ext}")
        )

        let plan = FolderOrganizerRules.plan(
            entries: [marchPhoto, novArchive, noExtNote],
            rules: [templateRule],
            now: makeDate(year: 2026, month: 12, day: 2),
            existingNamesByFolder: [:],
            calendar: utcCalendar
        )

        XCTAssertEqual(plan.steps.count, 3)
        XCTAssertEqual(plan.steps[0].resolvedTargetPath, "/tmp/downloads/Sorted/2025/03/jpg/DSC0042.JPG")
        XCTAssertEqual(plan.steps[1].resolvedTargetPath, "/tmp/downloads/Sorted/2026/11/zip/backup.zip")
        XCTAssertEqual(plan.steps[2].resolvedTargetPath, "/tmp/downloads/Sorted/2026/01/other/README_RELEASE")
    }

    func testCollisionAutoRenamingAgainstDiskAndWithinSamePlanZeroOverwriteGuarantee() {
        // Simulate:
        // 1) `/tmp/downloads/Images` on disk ALREADY contains `photo.jpg` and `photo (2).jpg` (case-insensitive check: `PHOTO (2).JPG`).
        // 2) Two entries from different case or already-numbered names (`photo.jpg`, `Photo.jpg`, `photo (2).jpg`, `archive.tar.gz`)
        //    all route into `/tmp/downloads/Images` or `/tmp/downloads/Archives`.
        let entries = [
            makeEntry(name: "photo.jpg"),
            makeEntry(name: "Photo.JPG"),
            makeEntry(name: "photo (2).jpg"),
            makeEntry(name: "backup.tar.gz"),
            makeEntry(name: "README"),
        ]

        let rules = [
            OrganizerRule(name: "Images", extensions: ["jpg"], action: .moveToSubfolder("Images")),
            OrganizerRule(name: "Archives", extensions: ["gz"], action: .moveToSubfolder("Archives")),
            OrganizerRule(name: "Readme", nameContains: "readme", action: .moveToSubfolder("Docs")),
        ]

        let existingOnDisk: [String: Set<String>] = [
            "/tmp/downloads/Images": ["photo.jpg", "PHOTO (2).JPG"],
            "/tmp/downloads/Archives": ["backup.tar.gz"],
            "/tmp/downloads/Docs": ["readme"],
        ]

        let plan = FolderOrganizerRules.plan(
            entries: entries,
            rules: rules,
            now: makeDate(year: 2026, month: 12, day: 2),
            existingNamesByFolder: existingOnDisk,
            calendar: utcCalendar
        )

        XCTAssertEqual(plan.steps.count, 5)
        XCTAssertEqual(plan.conflictRenameCount, 5)

        XCTAssertEqual(plan.steps[0].resolvedTargetPath, "/tmp/downloads/Images/photo (3).jpg")
        XCTAssertTrue(plan.steps[0].conflictRenamed)

        XCTAssertEqual(plan.steps[1].resolvedTargetPath, "/tmp/downloads/Images/Photo (4).JPG")
        XCTAssertTrue(plan.steps[1].conflictRenamed)

        XCTAssertEqual(plan.steps[2].resolvedTargetPath, "/tmp/downloads/Images/photo (5).jpg")
        XCTAssertTrue(plan.steps[2].conflictRenamed)

        XCTAssertEqual(plan.steps[3].resolvedTargetPath, "/tmp/downloads/Archives/backup (2).tar.gz")
        XCTAssertTrue(plan.steps[3].conflictRenamed)

        XCTAssertEqual(plan.steps[4].resolvedTargetPath, "/tmp/downloads/Docs/README (2)")
        XCTAssertTrue(plan.steps[4].conflictRenamed)

        // Zero-overwrite invariant: no resolved target may collide (case-insensitively) with disk or with any sibling step.
        var allTargetKeys: Set<String> = []
        for (folder, names) in existingOnDisk {
            for n in names {
                allTargetKeys.insert(((folder as NSString).appendingPathComponent(n)).lowercased())
            }
        }
        for step in plan.steps {
            let key = step.resolvedTargetPath.lowercased()
            XCTAssertFalse(allTargetKeys.contains(key), "Target \(step.resolvedTargetPath) collided with existing or planned path!")
            allTargetKeys.insert(key)
        }
    }

    func testSkipsHiddenDotfilesTempArtifactsSymlinksAndPlainDirectories() {
        let entries = [
            makeEntry(name: ".DS_Store"),
            makeEntry(name: ".git", kind: .directory),
            makeEntry(name: ".env"),
            makeEntry(name: ".report.pdf.xfinder-tmp-91a2", isHidden: true),
            makeEntry(name: "partial.xfinder-tmp-1234.zip", isHidden: false),
            makeEntry(name: "HiddenFlagged.zip", isHidden: true),
            makeEntry(name: "Images", kind: .directory),
            makeEntry(name: "Subfolder.zip", kind: .directory), // plain folder ending in .zip
            makeEntry(name: "XFinder.app", kind: .directory, isPackage: true),
            makeEntry(name: "Symlink.zip", kind: .symlink),
            makeEntry(name: "Real.zip"),
        ]

        let rules = [
            OrganizerRule(name: "All Zips", extensions: ["zip"], action: .moveToSubfolder("Archives")),
            OrganizerRule(name: "Any Name", minSizeBytes: 0, action: .moveToSubfolder("Misc")),
        ]

        let plan = FolderOrganizerRules.plan(
            entries: entries,
            rules: rules,
            now: makeDate(year: 2026, month: 12, day: 2),
            existingNamesByFolder: [:],
            calendar: utcCalendar
        )

        XCTAssertEqual(plan.steps.map(\.sourceName), ["Real.zip"])

        let skipReasons = Dictionary(uniqueKeysWithValues: plan.skipped.map { ($0.sourceName, $0.reason) })
        XCTAssertEqual(skipReasons[".DS_Store"], .hiddenOrTemp)
        XCTAssertEqual(skipReasons[".git"], .hiddenOrTemp)
        XCTAssertEqual(skipReasons[".env"], .hiddenOrTemp)
        XCTAssertEqual(skipReasons[".report.pdf.xfinder-tmp-91a2"], .hiddenOrTemp)
        XCTAssertEqual(skipReasons["partial.xfinder-tmp-1234.zip"], .hiddenOrTemp)
        XCTAssertEqual(skipReasons["HiddenFlagged.zip"], .hiddenOrTemp)
        XCTAssertEqual(skipReasons["Images"], .directory)
        XCTAssertEqual(skipReasons["Subfolder.zip"], .directory)
        XCTAssertEqual(skipReasons["XFinder.app"], .directory)
        XCTAssertEqual(skipReasons["Symlink.zip"], .unsupportedKind)
    }

    func testRejectsPathTraversalAbsoluteSubfolderEmptyConditionAndSelfNestingDirectory() {
        let fileEntry = makeEntry(name: "secret.txt")
        let targetDirEntry = makeEntry(name: "ArchiveBox", kind: .directory)
        let otherDirEntry = makeEntry(name: "OldProject", kind: .directory)

        let traversalRule = OrganizerRule(name: "Escape", extensions: ["txt"], action: .moveToSubfolder("../../Outside"))
        let absoluteRule = OrganizerRule(name: "Abs", extensions: ["txt"], action: .moveToSubfolder("/etc/outside"))
        let hiddenDestRule = OrganizerRule(name: "HiddenDest", extensions: ["txt"], action: .moveToSubfolder(".secret"))
        let emptyCatchAll = OrganizerRule(name: "EmptyCatchAll", action: .moveToSubfolder("Everything"))
        let badRegexRule = OrganizerRule(name: "BrokenRegex", regexPattern: "[unclosed(", action: .moveToSubfolder("Broken"))

        let plan1 = FolderOrganizerRules.plan(
            entries: [fileEntry],
            rules: [emptyCatchAll, badRegexRule, traversalRule],
            now: makeDate(year: 2026, month: 12, day: 2)
        )
        XCTAssertTrue(plan1.steps.isEmpty)
        XCTAssertEqual(plan1.skipped.first?.reason, .unsafeDestination)

        let plan2 = FolderOrganizerRules.plan(entries: [fileEntry], rules: [absoluteRule])
        XCTAssertTrue(plan2.steps.isEmpty)
        XCTAssertEqual(plan2.skipped.first?.reason, .unsafeDestination)

        let plan3 = FolderOrganizerRules.plan(entries: [fileEntry], rules: [hiddenDestRule])
        XCTAssertTrue(plan3.steps.isEmpty)
        XCTAssertEqual(plan3.skipped.first?.reason, .unsafeDestination)

        // Explicit directory matching refuses moving `ArchiveBox` into `ArchiveBox/2026`, while allowing `OldProject` -> `ArchiveBox/2026`.
        let dirRule = OrganizerRule(
            name: "Move Project Folders",
            nameContains: "project",
            matchDirectories: true,
            action: .moveToSubfolder("ArchiveBox/2026")
        )
        let unsafeSelfRule = OrganizerRule(
            name: "Self Nest",
            nameContains: "archivebox",
            matchDirectories: true,
            action: .moveToSubfolder("ArchiveBox/2026")
        )
        let dirPlan = FolderOrganizerRules.plan(
            entries: [targetDirEntry, otherDirEntry],
            rules: [unsafeSelfRule, dirRule],
            now: makeDate(year: 2026, month: 12, day: 2)
        )
        XCTAssertEqual(dirPlan.steps.map(\.sourceName), ["OldProject"])
        XCTAssertEqual(dirPlan.steps.first?.resolvedTargetPath, "/tmp/downloads/ArchiveBox/2026/OldProject")
        XCTAssertEqual(dirPlan.skipped.first?.sourceName, "ArchiveBox")
        XCTAssertEqual(dirPlan.skipped.first?.reason, .unsafeDestination)
    }

    func testOrganizerRuleCodableRoundTrip() throws {
        let original = FolderOrganizerRules.starterPresets
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode([OrganizerRule].self, from: encoded)
        XCTAssertEqual(decoded, original)
    }
}
