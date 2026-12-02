import Foundation

/// XF-T30 — Finder/FileOctopus "Group By" (Icon, List, Column views; Gallery has none, only Sort By). W1 declares the
/// cases so the toolbar's Group menu and the pane state can name them; W2 implements the grouping itself (headers such
/// as Today / Yesterday / Previous 7 Days). Pure, symlinked into the test package.
enum GroupBy: String, Codable, CaseIterable, Sendable {
    case none, name, kind, application, dateLastOpened, dateAdded, dateModified, dateCreated, size, tags

    /// L10n store key (the Vietnamese text itself).
    var titleKey: String {
        switch self {
        case .none: return "Không nhóm"
        case .name: return "Tên"
        case .kind: return "Loại"
        case .application: return "Ứng dụng"
        case .dateLastOpened: return "Ngày mở gần nhất"
        case .dateAdded: return "Ngày thêm"
        case .dateModified: return "Ngày sửa"
        case .dateCreated: return "Ngày tạo"
        case .size: return "Cỡ"
        case .tags: return "Các thẻ"
        }
    }
}

/// XF-T30 W2 — one group of a grouped listing. `titleKey` is an L10n key; `titleArg` a value shown after it (a month
/// name, a year, a kind or tag name) that is not translated.
struct EntrySection: Equatable, Sendable {
    let titleKey: String
    let titleArg: String?
    let entries: IndexedEntries

    init(titleKey: String, titleArg: String?, entries: IndexedEntries) {
        self.titleKey = titleKey
        self.titleArg = titleArg
        self.entries = entries
    }

    init(titleKey: String, titleArg: String?, entries: [DirectoryEntry]) {
        self.titleKey = titleKey
        self.titleArg = titleArg
        self.entries = IndexedEntries(entries)
    }

    /// The header text every view shows: the translated key, then the verbatim argument; a label-only section (a kind,
    /// application or tag name) has an empty key and shows just the argument.
    func displayTitle(translate: (String) -> String) -> String {
        let title: String = titleKey.isEmpty ? "" : translate(titleKey)
        guard let arg: String = titleArg, !arg.isEmpty else { return title }
        return title.isEmpty ? arg : "\(title) \(arg)"
    }
}

extension GroupBy {
    /// Groups `entries` (already filtered) into sections in display order, each section sorted by `sort` — rules in
    /// contract XF-T30-w2 §1 (relative dates Today / Yesterday / Previous 7 Days / Previous 30 Days / months / years,
    /// first letter, kind, application, size buckets, tags). `.none` ⇒ one section with every entry. W2 builder (pure).
    static func sections(_ entries: [DirectoryEntry], by group: GroupBy, sort: SortOrder, foldersFirst: Bool, now: Date,
                         calendar: Calendar, kindName: (DirectoryEntry) -> String,
                         appName: (DirectoryEntry) -> String?) -> [EntrySection] {
        sections(IndexedEntries(entries), by: group, sort: sort, foldersFirst: foldersFirst, now: now,
                 calendar: calendar, kindName: kindName, appName: appName)
    }

    /// Zero-copy overload operating over `IndexedEntries`: buckets `Int32` indices into `IndexedEntries` slices of the
    /// same `DirectoryListing` without moving or copying `DirectoryEntry` values.
    static func sections(_ entries: IndexedEntries, by group: GroupBy, sort: SortOrder, foldersFirst: Bool, now: Date,
                         calendar: Calendar, kindName: (DirectoryEntry) -> String,
                         appName: (DirectoryEntry) -> String?) -> [EntrySection] {
        let listing: DirectoryListing = entries.listing
        func finish(_ buckets: [(key: String, arg: String?, order: ContiguousArray<Int32>)]) -> [EntrySection] {
            buckets
                .filter { !$0.order.isEmpty }
                .map { bucket in
                    let sortedOrder = listing.sortedIndices(bucket.order, by: sort, foldersFirst: foldersFirst, kindName: kindName)
                    return EntrySection(titleKey: bucket.key, titleArg: bucket.arg,
                                        entries: IndexedEntries(listing: listing, order: sortedOrder))
                }
        }

        switch group {
        case .none:
            // `.none` must still produce exactly one section (never zero) so a caller can always show
            // something, even when `entries` itself is empty.
            let sortedOrder = listing.sortedIndices(entries.order, by: sort, foldersFirst: foldersFirst, kindName: kindName)
            return [EntrySection(titleKey: "", titleArg: nil,
                                  entries: IndexedEntries(listing: listing, order: sortedOrder))]

        case .dateLastOpened:
            return finish(dateSections(entries, dateOf: { $0.lastOpened }, now: now, calendar: calendar))
        case .dateAdded:
            return finish(dateSections(entries, dateOf: { $0.added }, now: now, calendar: calendar))
        case .dateCreated:
            return finish(dateSections(entries, dateOf: { $0.created }, now: now, calendar: calendar))
        case .dateModified:
            return finish(dateSections(entries, dateOf: { $0.modified }, now: now, calendar: calendar))

        case .name:
            return finish(nameSections(entries))

        case .kind:
            return finish(labelSections(entries) { kindName($0) })

        case .application:
            // Unresolvable application ⇒ the translated "Không rõ" group, placed last (review 2026-10-25: the raw
            // Vietnamese literal went out as an untranslated `titleArg`).
            var knownOrder: ContiguousArray<Int32> = []
            var unknownOrder: ContiguousArray<Int32> = []
            for rawIdx in entries.order {
                if appName(listing.entries[Int(rawIdx)]) != nil {
                    knownOrder.append(rawIdx)
                } else {
                    unknownOrder.append(rawIdx)
                }
            }
            let known = IndexedEntries(listing: listing, order: knownOrder)
            return finish(labelSections(known) { appName($0) ?? "" } + [(key: "Không rõ", arg: nil, order: unknownOrder)])

        case .size:
            return finish(sizeSections(entries))

        case .tags:
            return finish(tagSections(entries))
        }
    }

    // MARK: - Date

    /// Today · Yesterday · Previous 7 Days · Previous 30 Days · one section per month so far this year (most recent
    /// first) · one section per earlier year (most recent first) · "no date" last. A date exactly 7 (or 30) days
    /// before `now`, by calendar day, is the OLDEST day still inside the "Previous 7/30 Days" bucket (a closed
    /// interval on whole days, matching Finder: "trong 7 ngày qua" includes the 7th day back).
    private static func dateSections(
        _ entries: IndexedEntries, dateOf: (DirectoryEntry) -> Date?, now: Date, calendar: Calendar
    ) -> [(key: String, arg: String?, order: ContiguousArray<Int32>)] {
        let today = calendar.startOfDay(for: now)
        let thisYear = calendar.component(.year, from: now)
        guard let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: today),
              let sevenDaysAgoStart = calendar.date(byAdding: .day, value: -7, to: today),
              let thirtyDaysAgoStart = calendar.date(byAdding: .day, value: -30, to: today)
        else {
            return [(key: "Chưa có ngày", arg: nil, order: entries.order)]
        }

        var todayBucket: ContiguousArray<Int32> = []
        var yesterdayBucket: ContiguousArray<Int32> = []
        var sevenDaysBucket: ContiguousArray<Int32> = []
        var thirtyDaysBucket: ContiguousArray<Int32> = []
        var monthBuckets: [Int: ContiguousArray<Int32>] = [:]          // month (1...12) -> indices, this year
        var yearBuckets: [Int: ContiguousArray<Int32>] = [:]           // year -> indices, earlier years
        var noDateBucket: ContiguousArray<Int32> = []

        let backing = entries.listing.entries
        for rawIdx in entries.order {
            let entry = backing[Int(rawIdx)]
            guard let date = dateOf(entry) else {
                noDateBucket.append(rawIdx)
                continue
            }
            let day = calendar.startOfDay(for: date)
            if day >= today {
                todayBucket.append(rawIdx)
            } else if day >= yesterdayStart {
                yesterdayBucket.append(rawIdx)
            } else if day >= sevenDaysAgoStart {
                sevenDaysBucket.append(rawIdx)
            } else if day >= thirtyDaysAgoStart {
                thirtyDaysBucket.append(rawIdx)
            } else {
                let year = calendar.component(.year, from: date)
                if year == thisYear {
                    let month = calendar.component(.month, from: date)
                    monthBuckets[month, default: []].append(rawIdx)
                } else {
                    yearBuckets[year, default: []].append(rawIdx)
                }
            }
        }

        var result: [(key: String, arg: String?, order: ContiguousArray<Int32>)] = [
            (key: "Hôm nay", arg: nil, order: todayBucket),
            (key: "Hôm qua", arg: nil, order: yesterdayBucket),
            (key: "7 ngày trước", arg: nil, order: sevenDaysBucket),
            (key: "30 ngày trước", arg: nil, order: thirtyDaysBucket),
        ]
        for month in stride(from: 12, through: 1, by: -1) {
            guard let bucket = monthBuckets[month] else { continue }
            result.append((key: "", arg: monthName(month, calendar: calendar), order: bucket))
        }
        for year in yearBuckets.keys.sorted(by: >) {
            result.append((key: "", arg: String(year), order: yearBuckets[year] ?? []))
        }
        result.append((key: "Chưa có ngày", arg: nil, order: noDateBucket))
        return result
    }

    /// Locale-correct standalone month name (e.g. "Tháng 10" with a Vietnamese locale, "October" with an English
    /// one) via `calendar.locale`, falling back to the device's current locale when the calendar carries none.
    private static func monthName(_ month: Int, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = calendar.locale ?? Locale.current
        let months = formatter.standaloneMonthSymbols ?? []
        guard month >= 1, month <= months.count else { return String(month) }
        return months[month - 1]
    }

    // MARK: - Name (first letter)

    /// "#" for a name whose folded first byte is not a letter (digits, symbols, non-Latin scripts fold to their own
    /// lowercase form so e.g. Vietnamese "Đ" still groups under "D", not "#").
    private static func nameSections(_ entries: IndexedEntries) -> [(key: String, arg: String?, order: ContiguousArray<Int32>)] {
        var buckets: [String: ContiguousArray<Int32>] = [:]
        var order: [String] = []
        let backing = entries.listing.entries
        for rawIdx in entries.order {
            let letter = firstLetterBucket(backing[Int(rawIdx)].name)
            if buckets[letter] == nil { order.append(letter) }
            buckets[letter, default: []].append(rawIdx)
        }
        return order.sorted().map { letter in (key: "", arg: letter, order: buckets[letter] ?? []) }
    }

    private static func firstLetterBucket(_ name: String) -> String {
        let folded = EntryRules.foldBytes(name)
        guard let first = folded.first, first >= 0x61, first <= 0x7A else { return "#" }
        return String(UnicodeScalar(first - 32))
    }

    // MARK: - Kind / Application (arbitrary label)

    private static func labelSections(
        _ entries: IndexedEntries, label: (DirectoryEntry) -> String
    ) -> [(key: String, arg: String?, order: ContiguousArray<Int32>)] {
        var buckets: [String: ContiguousArray<Int32>] = [:]
        var order: [String] = []
        let backing = entries.listing.entries
        for rawIdx in entries.order {
            let name = label(backing[Int(rawIdx)])
            if buckets[name] == nil { order.append(name) }
            buckets[name, default: []].append(rawIdx)
        }
        return order.sorted { EntryRules.naturalCompare(EntryRules.foldBytes($0), EntryRules.foldBytes($1)) < 0 }
            .map { name in (key: "", arg: name, order: buckets[name] ?? []) }
    }

    // MARK: - Size

    private static func sizeSections(_ entries: IndexedEntries) -> [(key: String, arg: String?, order: ContiguousArray<Int32>)] {
        var folders: ContiguousArray<Int32> = []
        var zero: ContiguousArray<Int32> = []
        var under100KB: ContiguousArray<Int32> = []
        var kb100ToMB1: ContiguousArray<Int32> = []
        var mb1To100: ContiguousArray<Int32> = []
        var mb100ToGB1: ContiguousArray<Int32> = []
        var overGB1: ContiguousArray<Int32> = []

        let kb: Int64 = 1024
        let mb = kb * 1024
        let gb = mb * 1024

        let backing = entries.listing.entries
        for rawIdx in entries.order {
            let entry = backing[Int(rawIdx)]
            if entry.size < 0 {
                folders.append(rawIdx)
            } else if entry.size == 0 {
                zero.append(rawIdx)
            } else if entry.size < 100 * kb {
                under100KB.append(rawIdx)
            } else if entry.size < mb {
                kb100ToMB1.append(rawIdx)
            } else if entry.size < 100 * mb {
                mb1To100.append(rawIdx)
            } else if entry.size < gb {
                mb100ToGB1.append(rawIdx)
            } else {
                overGB1.append(rawIdx)
            }
        }

        return [
            (key: "Không byte", arg: nil, order: zero),
            (key: "Dưới 100 KB", arg: nil, order: under100KB),
            (key: "Từ 100 KB đến 1 MB", arg: nil, order: kb100ToMB1),
            (key: "Từ 1 đến 100 MB", arg: nil, order: mb1To100),
            (key: "Từ 100 MB đến 1 GB", arg: nil, order: mb100ToGB1),
            (key: "Trên 1 GB", arg: nil, order: overGB1),
            (key: "Thư mục", arg: nil, order: folders),
        ]
    }

    // MARK: - Tags

    /// A multi-tag entry appears once, in the group of the FIRST tag in its own `tags` array (the order Finder already
    /// stores per file); groups themselves are ordered by first appearance across `entries`. "Không có thẻ" is last.
    private static func tagSections(_ entries: IndexedEntries) -> [(key: String, arg: String?, order: ContiguousArray<Int32>)] {
        var buckets: [String: ContiguousArray<Int32>] = [:]
        var order: [String] = []
        var untagged: ContiguousArray<Int32> = []
        let backing = entries.listing.entries
        for rawIdx in entries.order {
            let entry = backing[Int(rawIdx)]
            guard let first = entry.tags?.first, !first.isEmpty else {
                untagged.append(rawIdx)
                continue
            }
            if buckets[first] == nil { order.append(first) }
            buckets[first, default: []].append(rawIdx)
        }
        var result: [(key: String, arg: String?, order: ContiguousArray<Int32>)] =
            order.map { name in (key: "", arg: name, order: buckets[name] ?? []) }
        result.append((key: "Không có thẻ", arg: nil, order: untagged))
        return result
    }
}
