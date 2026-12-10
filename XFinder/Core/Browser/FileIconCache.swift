import AppKit
import UniformTypeIdentifiers
import QuickLookThumbnailing

/// XF-T28 cluster A / XF-T42 W2.
/// - Per-UTType shared icons and localized kind descriptions.
/// - O(1) monotonic-tick LRU for per-path custom icons and QuickLook thumbnails (no O(N) array scan on hit).
/// - 96 MiB byte-budget batch eviction down to 90 % (`IconCacheRules`), honoring `PressureRules.Plan`.
/// - In-flight `QLThumbnailGenerator.Request` tracking with cancellation per cell key (`prepareForReuse`) and per
///   pane navigation scope (`cancelAllPending(scope:)`).
@MainActor final class FileIconCache {
    static let shared = FileIconCache()

    private struct PathIconRecord {
        var image: NSImage
        var tick: UInt64
    }

    private struct ThumbRecord {
        var image: NSImage
        var tick: UInt64
        var bytes: Int
    }

    private struct InFlightThumb {
        let request: QLThumbnailGenerator.Request
        var scopes: Set<UUID>
        var waiters: [(scope: UUID?, completion: @MainActor (NSImage?) -> Void)]
    }

    /// One `NSImage` per UTType identifier (folders/packages/apps/volumes are NOT keyed this way — see `icon(forPath:)`).
    private var byType: [String: NSImage] = [:]
    /// One `localizedDescription` per lowercased extension (folders use `kindFolder` instead, never cached by ext).
    private var kindByExt: [String: String] = [:]
    private let kindFolder = "Thư mục"

    /// Monotonic clock incremented on every cache store or read hit (O(1) recency update).
    private var clock: UInt64 = 0

    /// LRU of real per-path icons (packages, `.app`s, mounted volumes, anything `isPackage`).
    private var pathIcons: [String: PathIconRecord] = [:]
    private let pathIconCapacity = 512
    private let pathIconEvictKeep = 460

    /// Byte-budgeted LRU of QuickLook thumbnails, keyed by `"path@side@scale"`.
    private var thumbs: [String: ThumbRecord] = [:]
    private(set) var totalThumbBytes: Int = 0
    let thumbBudgetBytes: Int = IconCacheRules.defaultBudgetBytes

    /// Active QuickLook thumbnail requests keyed by `"path@side@scale"`, plus reverse index by pane scope.
    private var inFlight: [String: InFlightThumb] = [:]
    private var keysByScope: [UUID: Set<String>] = [:]

    private init() {}

    static func thumbnailKey(forPath path: String, side: CGFloat, scale: CGFloat) -> String {
        "\(path)@\(side)@\(scale)"
    }

    func icon(for entry: DirectoryEntry) -> NSImage {
        if entry.isPackage || entry.kind == .directory && isVolumeRoot(entry.path) {
            return icon(forPath: entry.path)
        }
        if entry.kind == .directory {
            return sharedIcon(forType: .folder)
        }
        guard let type = utType(forExtension: entry.ext) else {
            return icon(forPath: entry.path)
        }
        return sharedIcon(forType: type)
    }

    func icon(forPath path: String) -> NSImage {
        if pathIcons[path] != nil {
            let tick = nextTick()
            pathIcons[path]?.tick = tick
            return pathIcons[path]!.image
        }
        let image = NSWorkspace.shared.icon(forFile: path)
        storePathIcon(path, image: image)
        return image
    }

    func kindName(for entry: DirectoryEntry) -> String {
        if entry.kind == .directory && !entry.isPackage { return L10n.t(kindFolder) }
        let ext = entry.ext
        if ext.isEmpty {
            return utType(forExtension: ext)?.localizedDescription ?? ""
        }
        if let cached = kindByExt[ext] { return cached }
        let name = utType(forExtension: ext)?.localizedDescription ?? ext.uppercased()
        kindByExt[ext] = name
        return name
    }

    /// Captures localized kind strings for `extensions` on `@MainActor` so off-main `arrange()` never crosses back
    /// into AppKit / `UTType` per entry.
    func kindSnapshot(forExtensions extensions: [String]) -> KindNameSnapshot {
        var snapshot: [String: String] = [:]
        snapshot.reserveCapacity(extensions.count)
        for ext in extensions where !ext.isEmpty {
            if let cached = kindByExt[ext] {
                snapshot[ext] = cached
            } else {
                let resolved = utType(forExtension: ext)?.localizedDescription ?? ext.uppercased()
                kindByExt[ext] = resolved
                snapshot[ext] = resolved
            }
        }
        let emptyKind = utType(forExtension: "")?.localizedDescription ?? ""
        return KindNameSnapshot(byExtension: snapshot, folderKind: L10n.t(kindFolder), emptyExtensionKind: emptyKind)
    }

    /// Lazy, per-visible-cell only — never call this for an entire folder eagerly (evidence doc §5).
    func thumbnail(
        forPath path: String,
        side: CGFloat,
        scale: CGFloat,
        scope: UUID? = nil,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) {
        let key = Self.thumbnailKey(forPath: path, side: side, scale: scale)
        if thumbs[key] != nil {
            let tick = nextTick()
            thumbs[key]?.tick = tick
            completion(thumbs[key]?.image)
            return
        }
        if inFlight[key] != nil {
            if let scope {
                inFlight[key]?.scopes.insert(scope)
                keysByScope[scope, default: []].insert(key)
            }
            inFlight[key]?.waiters.append((scope: scope, completion: completion))
            return
        }
        let url = URL(fileURLWithPath: path)
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: side, height: side),
            scale: scale,
            representationTypes: .thumbnail)
        var initialScopes: Set<UUID> = []
        if let scope {
            initialScopes.insert(scope)
            keysByScope[scope, default: []].insert(key)
        }
        inFlight[key] = InFlightThumb(
            request: request,
            scopes: initialScopes,
            waiters: [(scope: scope, completion: completion)]
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] representation, _ in
            let image = representation?.nsImage
            Task { @MainActor in
                guard let self else { return }
                guard let active = self.inFlight.removeValue(forKey: key) else {
                    // Already cancelled via `cancelThumbnail` or `cancelAllPending(scope:)` — drop stale result.
                    return
                }
                for scopeID in active.scopes {
                    self.keysByScope[scopeID]?.remove(key)
                    if self.keysByScope[scopeID]?.isEmpty == true {
                        self.keysByScope.removeValue(forKey: scopeID)
                    }
                }
                if let image {
                    self.storeThumb(key, image: image, requestedSide: side, scale: scale)
                }
                for waiter in active.waiters {
                    waiter.completion(image)
                }
            }
        }
    }

    /// Cancels an in-flight thumbnail request by its exact cache key (e.g. from `IconItem.prepareForReuse`).
    func cancelThumbnail(key: String) {
        guard let active = inFlight.removeValue(forKey: key) else { return }
        for scopeID in active.scopes {
            keysByScope[scopeID]?.remove(key)
            if keysByScope[scopeID]?.isEmpty == true {
                keysByScope.removeValue(forKey: scopeID)
            }
        }
        QLThumbnailGenerator.shared.cancel(active.request)
        for waiter in active.waiters {
            waiter.completion(nil)
        }
    }

    func cancelThumbnail(forPath path: String, side: CGFloat, scale: CGFloat) {
        cancelThumbnail(key: Self.thumbnailKey(forPath: path, side: side, scale: scale))
    }

    /// Cancels all pending `QLThumbnailGenerator.Request`s associated with `scope` (e.g. when a pane navigates to
    /// another folder or closes). If another live pane is also awaiting the same key, only `scope`'s waiter is dropped.
    func cancelAllPending(scope: UUID) {
        guard let keys = keysByScope.removeValue(forKey: scope), !keys.isEmpty else { return }
        var cancelledWaiters: [@MainActor (NSImage?) -> Void] = []
        for key in keys {
            guard var active = inFlight[key] else { continue }
            active.scopes.remove(scope)
            var kept: [(scope: UUID?, completion: @MainActor (NSImage?) -> Void)] = []
            for waiter in active.waiters {
                if waiter.scope == scope {
                    cancelledWaiters.append(waiter.completion)
                } else {
                    kept.append(waiter)
                }
            }
            active.waiters = kept
            if active.waiters.isEmpty {
                inFlight.removeValue(forKey: key)
                QLThumbnailGenerator.shared.cancel(active.request)
            } else {
                inFlight[key] = active
            }
        }
        for completion in cancelledWaiters {
            completion(nil)
        }
    }

    /// Closing the last browser window: drop everything and cancel all pending thumbnail work.
    func purge() {
        let pending = Array(inFlight.values)
        inFlight.removeAll()
        keysByScope.removeAll()
        for active in pending {
            QLThumbnailGenerator.shared.cancel(active.request)
        }
        byType.removeAll()
        kindByExt.removeAll()
        pathIcons.removeAll()
        thumbs.removeAll()
        totalThumbBytes = 0
        clock = 0
        for active in pending {
            for waiter in active.waiters {
                waiter.completion(nil)
            }
        }
    }

    /// XF-T32 W0 — memory pressure: keep the newest `PressureRules.keepCount` thumbnails and per-path icons
    /// (critical drops per-path icons entirely); the per-type icons and kind names are a few KB and stay.
    func relieve(_ plan: PressureRules.Plan) {
        let keepThumbs: Int = PressureRules.keepCount(of: thumbs.count, plan: plan)
        if keepThumbs == 0 {
            thumbs.removeAll()
            totalThumbBytes = 0
        } else if thumbs.count > keepThumbs {
            let victims = IconCacheRules.countEvictionVictims(
                items: thumbs.map { (key: $0.key, tick: $0.value.tick) },
                keepCount: keepThumbs
            )
            for key in victims {
                if let removed = thumbs.removeValue(forKey: key) {
                    totalThumbBytes = max(0, totalThumbBytes - removed.bytes)
                }
            }
        }

        let keepIcons: Int = plan.dropPathIcons ? 0 : PressureRules.keepCount(of: pathIcons.count, plan: plan)
        if keepIcons == 0 {
            pathIcons.removeAll()
        } else if pathIcons.count > keepIcons {
            let iconVictims = IconCacheRules.countEvictionVictims(
                items: pathIcons.map { (key: $0.key, tick: $0.value.tick) },
                keepCount: keepIcons
            )
            for path in iconVictims {
                pathIcons.removeValue(forKey: path)
            }
        }
    }

    // MARK: - Private

    @inline(__always)
    private func nextTick() -> UInt64 {
        clock &+= 1
        return clock
    }

    private func utType(forExtension ext: String) -> UTType? {
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)
    }

    private func sharedIcon(forType type: UTType) -> NSImage {
        if let cached = byType[type.identifier] { return cached }
        let image = NSWorkspace.shared.icon(for: type)
        byType[type.identifier] = image
        return image
    }

    /// A directory that is itself a mount point (statfs reports it as its own mount point) gets a disk icon,
    /// not the shared folder glyph.
    private func isVolumeRoot(_ path: String) -> Bool {
        DirectoryReader.volumePath(of: path) == path
    }

    private func storePathIcon(_ path: String, image: NSImage) {
        let tick = nextTick()
        if pathIcons[path] != nil {
            pathIcons[path] = PathIconRecord(image: image, tick: tick)
            return
        }
        if pathIcons.count >= pathIconCapacity {
            let victims = IconCacheRules.countEvictionVictims(
                items: pathIcons.map { (key: $0.key, tick: $0.value.tick) },
                keepCount: pathIconEvictKeep
            )
            for victim in victims {
                pathIcons.removeValue(forKey: victim)
            }
        }
        pathIcons[path] = PathIconRecord(image: image, tick: tick)
    }

    private func estimateImageBytes(_ image: NSImage, requestedSide: CGFloat, scale: CGFloat) -> Int {
        var bestPixelsW = 0
        var bestPixelsH = 0
        for rep in image.representations {
            if rep.pixelsWide > bestPixelsW || rep.pixelsHigh > bestPixelsH {
                bestPixelsW = max(bestPixelsW, rep.pixelsWide)
                bestPixelsH = max(bestPixelsH, rep.pixelsHigh)
            }
        }
        if bestPixelsW > 0, bestPixelsH > 0 {
            return IconCacheRules.byteCost(pixelWidth: bestPixelsW, pixelHeight: bestPixelsH)
        }
        let fallbackW = Int((max(image.size.width, requestedSide) * max(1, scale)).rounded(.up))
        let fallbackH = Int((max(image.size.height, requestedSide) * max(1, scale)).rounded(.up))
        return IconCacheRules.byteCost(pixelWidth: fallbackW, pixelHeight: fallbackH)
    }

    private func storeThumb(_ key: String, image: NSImage, requestedSide: CGFloat, scale: CGFloat) {
        let bytes = estimateImageBytes(image, requestedSide: requestedSide, scale: scale)
        let tick = nextTick()
        if let existing = thumbs[key] {
            totalThumbBytes = max(0, totalThumbBytes - existing.bytes)
        }
        thumbs[key] = ThumbRecord(image: image, tick: tick, bytes: bytes)
        totalThumbBytes += bytes
        guard totalThumbBytes > thumbBudgetBytes else { return }
        let victims = IconCacheRules.evictionVictims(
            items: thumbs.map { (key: $0.key, tick: $0.value.tick, bytes: $0.value.bytes) },
            totalBytes: totalThumbBytes,
            budgetBytes: thumbBudgetBytes
        )
        for victim in victims {
            if let removed = thumbs.removeValue(forKey: victim) {
                totalThumbBytes = max(0, totalThumbBytes - removed.bytes)
            }
        }
    }
}
