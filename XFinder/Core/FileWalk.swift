import Foundation
import Darwin

/// A physical directory walk that sees every entry — the one walker for code that must not miss files.
///
/// `fts`, not `FileManager`: measured on macOS 27, EVERY FileManager listing API — `contentsOfDirectory(atPath:)`,
/// `contentsOfDirectory(at:)`, `enumerator(at:)`, `enumerator(atPath:)` — hides REGULAR FILES whose name starts with
/// "._" (with or without an AppleDouble header, even empty ones), while `readdir` lists them. Links and folders named
/// "._…" are still listed; `stat`, `fileExists` and `trashItem` work on them. (F1, 2026-10-13.)
enum FileWalk {
    enum Visit { case descend, skip }

    /// `SF_DATALESS` (`0x4000_0000` in `<sys/stat.h>`): iCloud / FileProvider placeholder whose contents are not
    /// resident on disk. Walking into a dataless directory or opening a dataless file can trigger cloud hydration.
    static let sfDatalessFlag: UInt32 = 0x4000_0000

    static func isDataless(stFlags: UInt32) -> Bool {
        (stFlags & sfDatalessFlag) != 0
    }

    /// `FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV`: never follows a link, never crosses into another volume, and skips
    /// `SF_DATALESS` placeholders without hydrating cloud items. The root itself is not visited. Links, unreadable
    /// folders and stat errors are never handed to `body`; `onOther` hears about them. `onLink`, when given, hears
    /// about symbolic links instead of `onOther`. `onDataless` hears about skipped `SF_DATALESS` files/directories.
    static func walk(_ root: URL, limit: Int, isCancelled: () -> Bool = { false }, onOther: () -> Void = {},
                     onLink: (() -> Void)? = nil, onDataless: () -> Void = {}, onDisk: Bool = false,
                     _ body: (_ url: URL, _ isDirectory: Bool, _ size: Int64) -> Visit)
        -> (entries: Int, truncated: Bool, cancelled: Bool) {
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(root.path), nil]
        defer { free(argv[0]) }
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return (0, false, false) }
        defer { fts_close(fts) }
        var entries = 0
        while let ent = fts_read(fts) {
            let info = Int32(ent.pointee.fts_info)
            if info == FTS_DP || ent.pointee.fts_level == 0 { continue }
            if isCancelled() { return (entries, false, true) }
            entries += 1
            if entries > limit { return (entries, true, false) }
            if info == FTS_SL || info == FTS_SLNONE, let onLink { onLink(); continue }
            guard info == FTS_D || info == FTS_F, let cpath = ent.pointee.fts_path else { onOther(); continue }
            let stFlags: UInt32 = ent.pointee.fts_statp?.pointee.st_flags ?? 0
            if Self.isDataless(stFlags: stFlags) {
                if info == FTS_D { fts_set(fts, ent, FTS_SKIP) }
                onDataless()
                continue
            }
            let isDir = info == FTS_D
            let size: Int64
            if isDir {
                size = 0
            } else if onDisk {
                size = Int64(ent.pointee.fts_statp?.pointee.st_blocks ?? 0) * 512
            } else {
                size = Int64(ent.pointee.fts_statp?.pointee.st_size ?? 0)
            }
            let url = URL(fileURLWithPath: String(cString: cpath), isDirectory: isDir)
            if body(url, isDir, size) == .skip, isDir { fts_set(fts, ent, FTS_SKIP) }
        }
        return (entries, false, false)
    }

    /// Total size of a file or a folder tree; nil when the root cannot be read at all (a protected container).
    /// When `onDisk == true`, sums allocated 512-byte blocks (`Int64(st_blocks) * 512`) rather than logical `st_size`.
    static func totalSize(_ url: URL, limit: Int = 500_000, onDisk: Bool = false) -> Int64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        if (st.st_flags & Self.sfDatalessFlag) != 0 {
            return 0
        }
        let mode = st.st_mode & S_IFMT
        if mode != S_IFDIR {
            if mode == S_IFLNK {
                // Match legacy `fileExists(atPath:isDirectory:)` behaviour when `url` itself is a symlink to a dir/file.
                var targetStat = stat()
                guard stat(url.path, &targetStat) == 0 else { return nil }
                if (targetStat.st_flags & Self.sfDatalessFlag) != 0 { return 0 }
                if (targetStat.st_mode & S_IFMT) != S_IFDIR {
                    return onDisk ? Int64(targetStat.st_blocks) * 512 : Int64(targetStat.st_size)
                }
            } else {
                return onDisk ? Int64(st.st_blocks) * 512 : Int64(st.st_size)
            }
        }
        guard access(url.path, R_OK | X_OK) == 0 else { return nil }
        var total: Int64 = 0
        _ = walk(url, limit: limit, onDisk: onDisk) { _, _, size in total += size; return .descend }
        return total
    }
}
