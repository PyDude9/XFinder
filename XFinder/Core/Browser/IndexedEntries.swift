import Foundation

/// XF-T42 W1 — Compact directory listing (`parentPath` stored once, extensions interned up to 4 096 entries,
/// folded name keys packed into one contiguous buffer) and `IndexedEntries`, a zero-copy `RandomAccessCollection`
/// view over `ContiguousArray<DirectoryEntry>` driven purely by an `Int32` index permutation.
/// Pure Foundation-only; symlinked into `Tests/XFinderLogicTests`.

/// Interns lowercased file extensions with a hard ceiling so a directory holding thousands of random hash
/// suffixes cannot grow the table without bound.
struct ExtensionInterner: Sendable, Equatable {
    static let maxUniqueExtensions: Int = 4_096

    private var byExtension: [String: String] = [:]
    private(set) var orderedExtensions: [String] = []

    init() {
        byExtension.reserveCapacity(64)
        orderedExtensions.reserveCapacity(64)
    }

    var uniqueCount: Int { orderedExtensions.count }

    mutating func intern(_ rawLowercased: String) -> String {
        if rawLowercased.isEmpty { return "" }
        if let existing: String = byExtension[rawLowercased] {
            return existing
        }
        guard orderedExtensions.count < Self.maxUniqueExtensions else {
            return rawLowercased
        }
        byExtension[rawLowercased] = rawLowercased
        orderedExtensions.append(rawLowercased)
        return rawLowercased
    }
}

/// Contiguous UTF-8 buffer of folded entry names (`EntryRules.foldBytes` semantics).
/// Entry `i`'s folded bytes live at `bytes[Int(starts[i]) ..< Int(starts[i + 1])]`.
struct FlatNameKeys: Sendable, Equatable {
    static let empty: FlatNameKeys = FlatNameKeys(bytes: [], starts: [0])

    let bytes: ContiguousArray<UInt8>
    let starts: ContiguousArray<Int32>

    init(bytes: ContiguousArray<UInt8>, starts: ContiguousArray<Int32>) {
        self.bytes = bytes
        self.starts = starts
    }

    init(entries: ContiguousArray<DirectoryEntry>) {
        let count: Int = entries.count
        guard count > 0 else {
            self = .empty
            return
        }
        var packedBytes: ContiguousArray<UInt8> = ContiguousArray<UInt8>()
        packedBytes.reserveCapacity(count * 20)
        var offsets: ContiguousArray<Int32> = ContiguousArray<Int32>()
        offsets.reserveCapacity(count + 1)
        offsets.append(0)
        for entry in entries {
            entry.appendFoldedUTF8(into: &packedBytes)
            offsets.append(Int32(clamping: packedBytes.count))
        }
        self.bytes = packedBytes
        self.starts = offsets
    }

    var entryCount: Int { max(0, starts.count - 1) }
}

/// Immutable, compact backing store for one folder's entries. Built once when a directory read or cache
/// lookup finishes; subsequent sort, filter, hidden-toggle and folders-first changes compute `Int32` index
/// arrays without copying `entries` or rebuilding `flatNameKeys`.
struct DirectoryListing: Sendable, Equatable {
    static let empty: DirectoryListing = DirectoryListing(
        parentPath: "",
        entries: [],
        extTable: [],
        flatNameKeys: .empty,
        foldersMask: []
    )

    let parentPath: String
    let entries: ContiguousArray<DirectoryEntry>
    let extTable: [String]
    let flatNameKeys: FlatNameKeys
    let foldersMask: ContiguousArray<Bool>

    init(
        parentPath: String,
        entries: ContiguousArray<DirectoryEntry>,
        extTable: [String],
        flatNameKeys: FlatNameKeys,
        foldersMask: ContiguousArray<Bool>
    ) {
        self.parentPath = parentPath
        self.entries = entries
        self.extTable = extTable
        self.flatNameKeys = flatNameKeys
        self.foldersMask = foldersMask
    }

    init(parentPath: String = "", entries: [DirectoryEntry]) {
        self.init(parentPath: parentPath, contiguousEntries: ContiguousArray(entries))
    }

    init(parentPath: String = "", contiguousEntries: ContiguousArray<DirectoryEntry>) {
        self.parentPath = parentPath
        let count: Int = contiguousEntries.count
        guard count > 0 else {
            self.entries = []
            self.extTable = []
            self.flatNameKeys = .empty
            self.foldersMask = []
            return
        }
        var interner: ExtensionInterner = ExtensionInterner()
        var folders: ContiguousArray<Bool> = ContiguousArray<Bool>()
        folders.reserveCapacity(count)
        for index in 0..<count {
            let ext: String = contiguousEntries[index].ext
            if !ext.isEmpty {
                _ = interner.intern(ext)
            }
            folders.append(contiguousEntries[index].isFolderLike)
        }
        self.entries = contiguousEntries
        self.extTable = interner.orderedExtensions
        self.flatNameKeys = FlatNameKeys(entries: contiguousEntries)
        self.foldersMask = folders
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    /// Identity permutation `0 ..< entries.count`.
    func allIndices() -> ContiguousArray<Int32> {
        let count: Int = entries.count
        guard count > 0 else { return [] }
        return ContiguousArray<Int32>(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            for i in 0..<count {
                buffer[i] = Int32(i)
            }
            initializedCount = count
        }
    }

    /// Indices surviving the `showHidden` toggle (`⇧⌘.`).
    func visibleIndices(showHidden: Bool) -> ContiguousArray<Int32> {
        if showHidden { return allIndices() }
        let count: Int = entries.count
        guard count > 0 else { return [] }
        var out: ContiguousArray<Int32> = ContiguousArray<Int32>()
        out.reserveCapacity(count)
        for i in 0..<count where !entries[i].isHidden {
            out.append(Int32(i))
        }
        return out
    }

    /// Filters `indices` in-place against `query` using prebuilt `flatNameKeys` (zero per-entry allocations).
    func filterIndices(_ indices: ContiguousArray<Int32>, query: String) -> ContiguousArray<Int32> {
        let words: [[UInt8]] = EntryRules.queryWords(for: query)
        guard !words.isEmpty, !indices.isEmpty else { return indices }
        var out: ContiguousArray<Int32> = ContiguousArray<Int32>()
        out.reserveCapacity(indices.count)
        flatNameKeys.bytes.withUnsafeBufferPointer { nameBuf in
            flatNameKeys.starts.withUnsafeBufferPointer { startsBuf in
                for rawIdx in indices {
                    let idx: Int = Int(rawIdx)
                    let start: Int = Int(startsBuf[idx])
                    let end: Int = Int(startsBuf[idx + 1])
                    var matchedAll: Bool = true
                    for word in words {
                        if !EntryRules.bufferContainsBytes(nameBuf, start: start, end: end, needle: word) {
                            matchedAll = false
                            break
                        }
                    }
                    if matchedAll {
                        out.append(rawIdx)
                    }
                }
            }
        }
        return out
    }

    /// Sorts `indices` according to `order` and `foldersFirst` without moving or copying `DirectoryEntry` values.
    /// Reuses `self.flatNameKeys` and `self.foldersMask` directly.
    func sortedIndices(
        _ indices: ContiguousArray<Int32>,
        by order: SortOrder,
        foldersFirst: Bool,
        kindName: (DirectoryEntry) -> String
    ) -> ContiguousArray<Int32> {
        guard indices.count > 1 else { return indices }
        var result: ContiguousArray<Int32> = indices
        let totalCount: Int = entries.count
        let ascending: Bool = order.ascending

        // Dedicated zero-branch hot path for `.name` sort (avoids thick-closure heap context & per-byte bounds checks).
        if order.key == .name {
            let applyFoldersFirst: Bool = foldersFirst
            entries.withUnsafeBufferPointer { entriesBuf in
                foldersMask.withUnsafeBufferPointer { foldersBuf in
                    flatNameKeys.bytes.withUnsafeBufferPointer { nameBuf in
                        flatNameKeys.starts.withUnsafeBufferPointer { nameStarts in
                            guard let entriesPtr = entriesBuf.baseAddress,
                                  let foldersPtr = foldersBuf.baseAddress,
                                  let startsPtr = nameStarts.baseAddress else { return }
                            let bytesPtr: UnsafePointer<UInt8>? = nameBuf.baseAddress
                            if applyFoldersFirst {
                                result.sort { rawX, rawY in
                                    let x: Int = Int(rawX)
                                    let y: Int = Int(rawY)
                                    let fx: Bool = foldersPtr[x]
                                    if fx != foldersPtr[y] { return fx }
                                    if let bp = bytesPtr {
                                        let c: Int = Self.naturalCompareUnchecked(
                                            bp,
                                            Int(startsPtr[x]), Int(startsPtr[x &+ 1]),
                                            Int(startsPtr[y]), Int(startsPtr[y &+ 1])
                                        )
                                        if c != 0 { return ascending ? c < 0 : c > 0 }
                                    }
                                    return entriesPtr[x].tieBreakPathLessThan(entriesPtr[y])
                                }
                            } else {
                                result.sort { rawX, rawY in
                                    let x: Int = Int(rawX)
                                    let y: Int = Int(rawY)
                                    if let bp = bytesPtr {
                                        let c: Int = Self.naturalCompareUnchecked(
                                            bp,
                                            Int(startsPtr[x]), Int(startsPtr[x &+ 1]),
                                            Int(startsPtr[y]), Int(startsPtr[y &+ 1])
                                        )
                                        if c != 0 { return ascending ? c < 0 : c > 0 }
                                    }
                                    return entriesPtr[x].tieBreakPathLessThan(entriesPtr[y])
                                }
                            }
                        }
                    }
                }
            }
            return result
        }

        // Only `.kind` needs per-entry folded kind bytes; fold each distinct localized kind string once.
        var kindBytesStorage: ContiguousArray<UInt8> = []
        var kindStartsStorage: ContiguousArray<Int32> = []
        if order.key == .kind {
            kindBytesStorage.reserveCapacity(indices.count * 16)
            kindStartsStorage = ContiguousArray<Int32>(repeating: 0, count: totalCount * 2)
            var foldedByKind: [String: [UInt8]] = [:]
            for rawIdx in result {
                let i: Int = Int(rawIdx)
                let k: String = kindName(entries[i])
                let folded: [UInt8]
                if let cached: [UInt8] = foldedByKind[k] {
                    folded = cached
                } else {
                    let computed: [UInt8] = EntryRules.foldBytes(k)
                    foldedByKind[k] = computed
                    folded = computed
                }
                let s0: Int32 = Int32(clamping: kindBytesStorage.count)
                kindBytesStorage.append(contentsOf: folded)
                let s1: Int32 = Int32(clamping: kindBytesStorage.count)
                kindStartsStorage[i * 2] = s0
                kindStartsStorage[i * 2 + 1] = s1
            }
        }

        let isDateKey: Bool = (order.key == .modified || order.key == .created || order.key == .added || order.key == .lastOpened)
        var denseTimestamps: ContiguousArray<Double> = []
        var denseSizes: ContiguousArray<Int64> = []
        if isDateKey {
            denseTimestamps = ContiguousArray<Double>(unsafeUninitializedCapacity: totalCount) { buf, initialized in
                for i in 0..<totalCount {
                    switch order.key {
                    case .modified: buf[i] = entries[i].modified.timeIntervalSince1970
                    case .created: buf[i] = entries[i].created.timeIntervalSince1970
                    case .added: buf[i] = entries[i].added?.timeIntervalSince1970 ?? .nan
                    case .lastOpened: buf[i] = entries[i].lastOpened?.timeIntervalSince1970 ?? .nan
                    default: buf[i] = .nan
                    }
                }
                initialized = totalCount
            }
        } else if order.key == .size {
            denseSizes = ContiguousArray<Int64>(unsafeUninitializedCapacity: totalCount) { buf, initialized in
                for i in 0..<totalCount { buf[i] = entries[i].size }
                initialized = totalCount
            }
        }

        entries.withUnsafeBufferPointer { entriesBuf in
            denseTimestamps.withUnsafeBufferPointer { datesBuf in
                denseSizes.withUnsafeBufferPointer { sizesBuf in
                    flatNameKeys.bytes.withUnsafeBufferPointer { nameBuf in
                        flatNameKeys.starts.withUnsafeBufferPointer { nameStarts in
                            kindBytesStorage.withUnsafeBufferPointer { kindBuf in
                                kindStartsStorage.withUnsafeBufferPointer { kindPairs in
                                    @inline(__always)
                                    func nameCmp(_ x: Int, _ y: Int) -> Int {
                                        guard let bp = nameBuf.baseAddress, let sp = nameStarts.baseAddress else { return 0 }
                                        return Self.naturalCompareUnchecked(
                                            bp,
                                            Int(sp[x]), Int(sp[x &+ 1]),
                                            Int(sp[y]), Int(sp[y &+ 1])
                                        )
                                    }

                                    result.sort { rawX, rawY in
                                        let x: Int = Int(rawX)
                                        let y: Int = Int(rawY)
                                        if isDateKey, let dp = datesBuf.baseAddress {
                                            let vx: Double = dp[x]
                                            let vy: Double = dp[y]
                                            let xNil: Bool = vx.isNaN
                                            let yNil: Bool = vy.isNaN
                                            if xNil != yNil { return !xNil }
                                            if !xNil, vx != vy {
                                                return ascending ? vx < vy : vx > vy
                                            }
                                        } else {
                                            let c: Int
                                            switch order.key {
                                            case .size:
                                                let sx: Int64 = sizesBuf[x]
                                                let sy: Int64 = sizesBuf[y]
                                                let xDir: Bool = sx < 0
                                                let yDir: Bool = sy < 0
                                                if xDir != yDir {
                                                    c = xDir ? -1 : 1
                                                } else if xDir {
                                                    c = 0
                                                } else {
                                                    c = sx == sy ? 0 : (sx < sy ? -1 : 1)
                                                }
                                            case .kind:
                                                if let kb = kindBuf.baseAddress, let kp = kindPairs.baseAddress {
                                                    c = Self.naturalCompareUnchecked(
                                                        kb,
                                                        Int(kp[x &* 2]), Int(kp[x &* 2 &+ 1]),
                                                        Int(kp[y &* 2]), Int(kp[y &* 2 &+ 1])
                                                    )
                                                } else {
                                                    c = 0
                                                }
                                            case .name, .modified, .created, .added, .lastOpened:
                                                c = 0
                                            }
                                            if c != 0 {
                                                return ascending ? c < 0 : c > 0
                                            }
                                        }
                                        let t: Int = nameCmp(x, y)
                                        if t != 0 { return t < 0 }
                                        return entriesBuf[x].tieBreakPathLessThan(entriesBuf[y])
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    @inline(__always)
    private static func naturalCompareUnchecked(
        _ buf: UnsafePointer<UInt8>,
        _ a0: Int, _ a1: Int,
        _ b0: Int, _ b1: Int
    ) -> Int {
        var p = a0, q = b0
        while p < a1 && q < b1 {
            let ca = buf[p], cb = buf[q]
            let da = ca >= 0x30 && ca <= 0x39
            let db = cb >= 0x30 && cb <= 0x39
            if da && db {
                var sp = p; while sp < a1 && buf[sp] == 0x30 { sp &+= 1 }
                var sq = q; while sq < b1 && buf[sq] == 0x30 { sq &+= 1 }
                var ep = sp; while ep < a1 && buf[ep] >= 0x30 && buf[ep] <= 0x39 { ep &+= 1 }
                var eq = sq; while eq < b1 && buf[eq] >= 0x30 && buf[eq] <= 0x39 { eq &+= 1 }
                let lenA = ep &- sp, lenB = eq &- sq
                if lenA != lenB { return lenA < lenB ? -1 : 1 }
                var offset = 0
                while offset < lenA {
                    let ba = buf[sp &+ offset], bb = buf[sq &+ offset]
                    if ba != bb { return ba < bb ? -1 : 1 }
                    offset &+= 1
                }
                p = ep; q = eq
                continue
            }
            if ca != cb { return ca < cb ? -1 : 1 }
            p &+= 1; q &+= 1
        }
        let remA = a1 &- p, remB = b1 &- q
        if remA == remB { return 0 }
        return remA < remB ? -1 : 1
    }

    /// Full visible -> filter -> sort pipeline returning an `IndexedEntries` view with zero entry copies.
    func arrange(
        showHidden: Bool,
        query: String,
        sort: SortOrder,
        foldersFirst: Bool,
        kindName: (DirectoryEntry) -> String
    ) -> IndexedEntries {
        let visible: ContiguousArray<Int32> = visibleIndices(showHidden: showHidden)
        let filtered: ContiguousArray<Int32> = filterIndices(visible, query: query)
        let ordered: ContiguousArray<Int32> = sortedIndices(filtered, by: sort, foldersFirst: foldersFirst, kindName: kindName)
        return IndexedEntries(listing: self, order: ordered)
    }
}

/// Zero-copy `RandomAccessCollection` view over a `DirectoryListing` and an `Int32` index order.
struct IndexedEntries: RandomAccessCollection, Equatable, ExpressibleByArrayLiteral, Sendable {
    typealias Element = DirectoryEntry
    typealias Index = Int

    static let empty: IndexedEntries = IndexedEntries(listing: .empty, order: [])

    let listing: DirectoryListing
    let order: ContiguousArray<Int32>

    init(listing: DirectoryListing, order: ContiguousArray<Int32>) {
        self.listing = listing
        self.order = order
    }

    init(_ entries: [DirectoryEntry], parentPath: String = "") {
        let built: DirectoryListing = DirectoryListing(parentPath: parentPath, entries: entries)
        self.listing = built
        self.order = built.allIndices()
    }

    init(arrayLiteral elements: DirectoryEntry...) {
        self.init(elements)
    }

    var startIndex: Int { 0 }
    var endIndex: Int { order.count }
    var count: Int { order.count }
    var isEmpty: Bool { order.isEmpty }

    subscript(position: Int) -> DirectoryEntry {
        listing.entries[Int(order[position])]
    }

    /// Produces a subset `IndexedEntries` sharing the same `listing` storage without copying `DirectoryEntry` structs.
    func subview(matching predicate: (DirectoryEntry) -> Bool) -> IndexedEntries {
        guard !order.isEmpty else { return .empty }
        var kept: ContiguousArray<Int32> = ContiguousArray<Int32>()
        kept.reserveCapacity(order.count)
        for rawIdx in order where predicate(listing.entries[Int(rawIdx)]) {
            kept.append(rawIdx)
        }
        return IndexedEntries(listing: listing, order: kept)
    }

    static func == (lhs: IndexedEntries, rhs: IndexedEntries) -> Bool {
        guard lhs.order.count == rhs.order.count else { return false }
        if lhs.order.isEmpty { return true }
        for i in 0..<lhs.order.count {
            if lhs[i] != rhs[i] { return false }
        }
        return true
    }
}

/// Snapshot of localized kind descriptions captured on `@MainActor` so off-main `arrange()` never touches `FileIconCache`.
struct KindNameSnapshot: Sendable {
    let byExtension: [String: String]
    let folderKind: String
    let emptyExtensionKind: String

    func kindName(for entry: DirectoryEntry) -> String {
        if entry.kind == .directory && !entry.isPackage {
            return folderKind
        }
        let ext: String = entry.ext
        if ext.isEmpty {
            return emptyExtensionKind
        }
        return byExtension[ext] ?? ext.uppercased()
    }
}

extension PinRules {
    /// Zero-copy overload over `IndexedEntries`: when `pins` is empty (the common case for >99 % of folders), returns
    /// `(pinned: [], rest: entries, stale: [], pinsFolderItself: false)` in O(1) without allocating or scanning.
    static func split(_ entries: IndexedEntries, folder: String, pins: [String])
        -> (pinned: [DirectoryEntry], rest: IndexedEntries, stale: [String], pinsFolderItself: Bool) {
        if pins.isEmpty {
            return (pinned: [], rest: entries, stale: [], pinsFolderItself: false)
        }
        let result = split(Array(entries), folder: folder, pins: pins)
        let pinnedPaths = Set(result.pinned.map(\.path))
        let rest = entries.subview { !pinnedPaths.contains($0.path) }
        return (pinned: result.pinned, rest: rest, stale: result.stale, pinsFolderItself: result.pinsFolderItself)
    }
}

extension PropertyRules {
    /// Zero-copy grouping of `IndexedEntries` by a custom `PropertyDefinition` (option order, unset last).
    static func indexedSections(
        _ entries: IndexedEntries,
        property: PropertyDefinition,
        selections: [String: UUID]
    ) -> [EntrySection] {
        guard !entries.isEmpty else { return [] }
        var slotByOption: [UUID: Int] = [:]
        slotByOption.reserveCapacity(property.options.count)
        for (index, option) in property.options.enumerated() where slotByOption[option.id] == nil {
            slotByOption[option.id] = index
        }
        let optionCount: Int = property.options.count
        var buckets: [ContiguousArray<Int32>] = Array(repeating: [], count: optionCount + 1)
        let backing = entries.listing.entries
        for rawIdx in entries.order {
            let path: String = backing[Int(rawIdx)].path
            let slot: Int = selections[path].flatMap { slotByOption[$0] } ?? optionCount
            buckets[slot].append(rawIdx)
        }
        var sections: [EntrySection] = []
        sections.reserveCapacity(optionCount + 1)
        for slot in 0..<optionCount where !buckets[slot].isEmpty {
            sections.append(EntrySection(titleKey: "", titleArg: property.options[slot].title,
                                         entries: IndexedEntries(listing: entries.listing, order: buckets[slot])))
        }
        if !buckets[optionCount].isEmpty {
            sections.append(EntrySection(titleKey: unsetTitleKey, titleArg: nil,
                                         entries: IndexedEntries(listing: entries.listing, order: buckets[optionCount])))
        }
        return sections
    }
}
