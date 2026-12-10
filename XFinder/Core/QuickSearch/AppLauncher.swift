import Foundation
import AppKit

/// Chỉ mục ứng dụng tốc độ cao cho Command Palette (< 0,2 ms/phím gõ):
/// - Quét hoàn toàn trên nền (`.utility`), tuyệt đối KHÔNG gọi `NSWorkspace.icon(forFile:)`
///   trong vòng quét — tránh đơ Main Thread 400–1500 ms ở phím gõ đầu tiên.
/// - Phủ toàn bộ thư mục ứng dụng macOS: `/Applications` (+ thư mục con cấp 1 như Utilities/Setapp),
///   `/System/Applications`, `/System/Applications/Utilities`, `~/Applications`, và `Finder.app`.
/// - Lưu sẵn tên tiếng Anh + tên hiển thị bản địa hoá (`Máy tính`, `Ghi chú`, `Cài đặt hệ thống`…)
///   cùng chữ cái viết tắt (`vsc`, `am`, `ss`…) đã gập dấu tiếng Việt từ lúc lập chỉ mục.
/// - Theo dõi `/Applications` và `~/Applications` bằng `DispatchSource` (0% CPU nền, không timer).
/// - Cache icon lười theo nhu cầu (O(1) `NSCache`, chỉ nạp tối đa cho ≤8 kết quả hiển thị).
final class AppLauncher: @unchecked Sendable {
    static let shared = AppLauncher()

    struct AppInfo: Sendable {
        let name: String
        let localizedName: String
        let foldedName: String
        let foldedLocalized: String
        let initials: String
        let bundleID: String
        let path: String
    }

    private var cachedApps: [AppInfo] = []
    private var hasIndexed = false
    private var isRefreshing = false
    private let cacheLock = NSLock()
    private let iconCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        return c
    }()
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var refreshDebounce: DispatchWorkItem?
    private let watcherQueue = DispatchQueue(label: "com.xfinder.applauncher.watch", qos: .utility)

    private init() {
        installFolderWatchers()
    }

    /// Khởi động lập chỉ mục nền ngay lúc mở XFinder (0 ms chặn Main Thread).
    func warmUpInBackground() {
        cacheLock.lock()
        let shouldStart = !hasIndexed && !isRefreshing
        if shouldStart { isRefreshing = true }
        cacheLock.unlock()
        guard shouldStart else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.scanAppsSync()
        }
    }

    func refreshApps() {
        cacheLock.lock()
        if isRefreshing {
            cacheLock.unlock()
            return
        }
        isRefreshing = true
        cacheLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.scanAppsSync()
        }
    }

    /// Tìm kiếm ứng dụng tức thì trong RAM (< 0,2 ms cho ~180–300 app).
    func search(query: String, limit: Int = 8) -> [QuickSearchResult] {
        let qFolded = QuickSearchMatcher.fold(query)
        guard !qFolded.isEmpty else { return [] }

        let apps = snapshotAppsEnsuringLoaded()
        let running = Self.runningAppMap()

        var hits: [(score: Int, isRunning: Bool, app: AppInfo)] = []
        hits.reserveCapacity(16)

        for app in apps {
            let alternates: [String] = app.foldedLocalized != app.foldedName
                ? [app.foldedLocalized, app.bundleID]
                : [app.bundleID]
            guard let s = QuickSearchMatcher.bestScore(
                queryFolded: qFolded,
                primaryFolded: app.foldedName,
                primaryInitials: app.initials,
                alternatesFolded: alternates
            ) else { continue }
            let runApp = running.byPath[app.path] ?? (!app.bundleID.isEmpty ? running.byBundleID[app.bundleID] : nil)
            hits.append((s, runApp != nil, app))
        }

        hits.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.app.name.localizedCaseInsensitiveCompare(rhs.app.name) == .orderedAscending
        }

        return hits.prefix(limit).map { hit in
            let runApp = running.byPath[hit.app.path] ?? (!hit.app.bundleID.isEmpty ? running.byBundleID[hit.app.bundleID] : nil)
            return makeResult(for: hit.app, matchScore: hit.score, runningApp: runApp)
        }
    }

    /// Gợi ý ứng dụng cho trạng thái mở bảng lệnh chưa gõ gì (ưu tiên frecency + đang chạy).
    func zeroQueryApps(
        frecency: [String: QuickSearchRankingRules.Record],
        now: TimeInterval,
        limit: Int = 6
    ) -> [QuickSearchResult] {
        let apps = snapshotAppsEnsuringLoaded()
        guard !apps.isEmpty else { return [] }
        let running = Self.runningAppMap()

        var ranked: [(score: Double, isRunning: Bool, app: AppInfo)] = []
        ranked.reserveCapacity(apps.count)
        for app in apps {
            let key = QuickSearchRankingRules.itemKey(
                typeRawValue: QuickSearchResult.ResultType.app.rawValue,
                title: app.name,
                subtitle: app.path
            )
            let frec = frecency[key].map { QuickSearchRankingRules.score(for: $0, now: now) } ?? 0
            let runApp = running.byPath[app.path] ?? (!app.bundleID.isEmpty ? running.byBundleID[app.bundleID] : nil)
            guard frec > 0 || runApp != nil else { continue }
            let composite = frec * 100.0 + (runApp != nil ? 12.0 : 0.0)
            ranked.append((composite, runApp != nil, app))
        }

        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.app.name.localizedCaseInsensitiveCompare(rhs.app.name) == .orderedAscending
        }

        return ranked.prefix(limit).map { item in
            let runApp = running.byPath[item.app.path] ?? (!item.app.bundleID.isEmpty ? running.byBundleID[item.app.bundleID] : nil)
            return makeResult(for: item.app, matchScore: 700, runningApp: runApp)
        }
    }

    func cachedIcon(forPath path: String) -> NSImage {
        let key = path as NSString
        if let hit = iconCache.object(forKey: key) { return hit }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 32, height: 32)
        iconCache.setObject(icon, forKey: key)
        return icon
    }

    /// Lightweight O(n) RAM snapshot of indexed macOS apps (zero disk I/O) for Dynamic Notch AI Apps & Favorite Apps cards.
    func installedAppsSnapshot() -> [(name: String, path: String, isRunning: Bool)] {
        cacheLock.lock()
        let snapshot = cachedApps
        cacheLock.unlock()
        guard !snapshot.isEmpty else {
            warmUpInBackground()
            return []
        }
        let running = Self.runningAppMap()
        return snapshot.map { app in
            let isRun = running.byPath[app.path] != nil
                || (!app.bundleID.isEmpty && running.byBundleID[app.bundleID] != nil)
            return (name: app.name, path: app.path, isRunning: isRun)
        }
    }

    // MARK: - Construction & Launch

    private func makeResult(for app: AppInfo, matchScore: Int, runningApp: NSRunningApplication?) -> QuickSearchResult {
        let icon = cachedIcon(forPath: app.path)
        let title = app.localizedName != app.name && !app.localizedName.isEmpty
            ? "\(app.name) · \(app.localizedName)"
            : app.name
        let path = app.path
        let isRunning = runningApp != nil
        let pid = runningApp?.processIdentifier
        return QuickSearchResult(
            type: .app,
            title: title,
            subtitle: path,
            icon: icon,
            matchScore: matchScore,
            isRunning: isRunning,
            primaryActionLabelKey: isRunning ? "Chuyển tới" : "Mở",
            secondaryActionLabelKey: "Hiện trong Finder",
            copyValue: path,
            action: { [weak self] in
                self?.launch(path: path)
            },
            secondaryAction: {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            },
            tertiaryAction: pid.map { targetPID in
                {
                    NSRunningApplication(processIdentifier: targetPID)?.terminate()
                }
            }
        )
    }

    private func launch(path: String) {
        let url = URL(fileURLWithPath: path)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
    }

    // MARK: - Fast Disk Scan (Zero Icon IPC)

    private func snapshotAppsEnsuringLoaded() -> [AppInfo] {
        cacheLock.lock()
        let loaded = hasIndexed
        let snap = cachedApps
        cacheLock.unlock()
        if loaded { return snap }
        // Fallback synchronous fast scan (no icon IPC => ~8-15 ms) if user hit ⌘K milliseconds after launch.
        scanAppsSync()
        cacheLock.lock()
        let fresh = cachedApps
        cacheLock.unlock()
        return fresh
    }

    private func scanAppsSync() {
        let home = NSHomeDirectory()
        let roots: [(dir: String, recurseOneLevel: Bool)] = [
            ("/Applications", true),
            ("/System/Applications", true),
            ("\(home)/Applications", true),
        ]

        let fm = FileManager.default
        var seenPaths: Set<String> = []
        var apps: [AppInfo] = []
        apps.reserveCapacity(220)

        func registerApp(at fullPath: String, fileName: String) {
            guard seenPaths.insert(fullPath).inserted else { return }
            let stem = (fileName as NSString).deletingPathExtension
            guard !stem.isEmpty else { return }
            let display = fm.displayName(atPath: fullPath)
            let cleanDisplay = display.hasSuffix(".app")
                ? (display as NSString).deletingPathExtension
                : display
            let bundleID = Self.fastBundleID(atAppPath: fullPath) ?? ""
            let foldedName = QuickSearchMatcher.fold(stem)
            let foldedLoc = QuickSearchMatcher.fold(cleanDisplay)
            let initials = QuickSearchMatcher.initials(of: stem)
            apps.append(AppInfo(
                name: stem,
                localizedName: cleanDisplay,
                foldedName: foldedName,
                foldedLocalized: foldedLoc,
                initials: initials,
                bundleID: bundleID,
                path: fullPath
            ))
        }

        for (dir, recurse) in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where !item.hasPrefix(".") {
                let fullPath = "\(dir)/\(item)"
                if item.hasSuffix(".app") {
                    registerApp(at: fullPath, fileName: item)
                } else if recurse {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue,
                       let subItems = try? fm.contentsOfDirectory(atPath: fullPath) {
                        for sub in subItems where sub.hasSuffix(".app") && !sub.hasPrefix(".") {
                            registerApp(at: "\(fullPath)/\(sub)", fileName: sub)
                        }
                    }
                }
            }
        }

        // Finder lives in CoreServices — TinyCast/Spotlight always include it.
        let finderPath = "/System/Library/CoreServices/Finder.app"
        if fm.fileExists(atPath: finderPath) {
            registerApp(at: finderPath, fileName: "Finder.app")
        }

        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        cacheLock.lock()
        cachedApps = apps
        hasIndexed = true
        isRefreshing = false
        cacheLock.unlock()
    }

    private static func fastBundleID(atAppPath appPath: String) -> String? {
        let plistPath = appPath + "/Contents/Info.plist"
        guard let data = FileManager.default.contents(atPath: plistPath),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let bid = dict["CFBundleIdentifier"] as? String else { return nil }
        return bid.lowercased()
    }

    private static func runningAppMap() -> (byPath: [String: NSRunningApplication], byBundleID: [String: NSRunningApplication]) {
        var byPath: [String: NSRunningApplication] = [:]
        var byBid: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let path = app.bundleURL?.path { byPath[path] = app }
            if let bid = app.bundleIdentifier?.lowercased() { byBid[bid] = app }
        }
        return (byPath, byBid)
    }

    // MARK: - Kernel Directory Watchers (0% Idle CPU)

    private func installFolderWatchers() {
        let dirs = ["/Applications", "\(NSHomeDirectory())/Applications"]
        for dir in dirs {
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete],
                queue: watcherQueue
            )
            src.setEventHandler { [weak self] in
                self?.scheduleWatcherRefresh()
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            watchers.append(src)
        }
    }

    private func scheduleWatcherRefresh() {
        refreshDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refreshApps()
        }
        refreshDebounce = work
        watcherQueue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
}
