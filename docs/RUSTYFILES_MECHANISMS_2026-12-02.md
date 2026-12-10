# rustyfiles 1.0.7 — cơ chế đọc từ mã nguồn & đối chiếu XFinder (2026-12-02)

Nguồn đối chiếu: `https://github.com/gelenmedya/rustyfiles` (MIT, v1.0.7, ~350k LOC Rust + 20,030 LOC Swift).
Mục đích: chép **cơ chế** tối ưu cho XFinder Browser (giữ nguyên kiến trúc Swift + AppKit/SwiftUI trên macOS; không đổi toàn bộ app sang Rust). **Không** chép mã nguồn trực tiếp.

---

## 1. Kết luận kiến trúc quan trọng nhất

`Cargo.toml` của chính `rustyfiles` xác nhận:

```toml
# The macOS app (Swift in macos/, its Rust bridge in crates/rf-mac) is built on the Mac only, as a workspace of its own.
exclude = ["crates/rf-mac", "macos", "vendor/velopack"]
```

- **Windows** (`rf-app` 137k LOC + `rf-win` 132k LOC): pure Rust + fork GPUI (`gpui-pre-windows`, hot-swap GPU↔CPU) + Win32/NTFS/D3D11/DirectComposition.
- **macOS** (`macos/` 20,030 LOC Swift + `crates/rf-mac` 2,387 LOC Rust): **100% UI viết bằng Swift + AppKit + Liquid Glass** (`NSTableView`, `NSCollectionView`, `QLPreviewPanel`), gọi xuống lõi Rust qua **UniFFI staticlib** (`librf_mac.a`).
- **XFinder hiện tại** (574 file Swift, 164,115 LOC; Browser chiếm 36,433 LOC ≈ 22%, phần còn lại 78% gắn chặt `AppKit`/`SwiftUI`/`AXUIElement`/`CGEventTap`/`ScreenCaptureKit`/`Vision`/`Speech`/`FoundationModels`/`IOKit`/`FinderSync`):
  - **Không rewrite toàn app sang Rust** (lỗ nặng: mất 6–12 tháng viết FFI `unsafe` cho 78% API chỉ có ở Apple, tốc độ syscall không đổi, mất native UX).
  - **Áp dụng trước 100% cơ chế hiệu năng & tính năng ngay trong Swift/Darwin** (P0 → P2), và chỉ cân nhắc nhúng 1 staticlib Rust nhỏ qua UniFFI (P3) cho 2–3 workload CPU thuần mà hệ sinh thái Swift không có đối thủ (`rarchive` RAR/7z/ISO, SoA NameIndex in-memory nếu SQLite chạm trần, hoặc QUIC LAN Drop).

---

## 2. Đối chiếu cơ chế từng lớp: rustyfiles vs XFinder hiện tại

| Lớp | Cơ chế của `rustyfiles` | Hiện trạng XFinder (`main`) | Kết luận hành động |
|---|---|---|---|
| **Đọc thư mục (syscall)** | Win: `FindFirstFileExW` (`FindExInfoBasic` + `LARGE_FETCH`) stream chunk 512. Mac (`rf-mac/src/lib.rs:447`): `read_dir` + `rayon` `lstat`/`stat` từng file. | `DirectoryReader.swift` dùng **`getattrlistbulk(2)`** 64 KiB (đo 97 ms / 100k file) — **nhanh hơn `rf-mac`**, nhưng return 1 cục cuối cùng (chưa stream batch, chưa cancel giữa batch). | **Giữ `getattrlistbulk(2)`**, thêm batch streaming 512–1024 entry + check `Task.isCancelled` giữa batch + fast probe ổ mạng. |
| **Bố cục bộ nhớ `Entry`** | `rf-core/src/entry.rs`: đường dẫn cha lưu **1 lần** trên listing; `ext` được intern vào `thread_local! HashMap` (cap 4096); không giữ full path trên từng row. | `DirectoryEntry.swift`: lặp lại `path: String` đầy đủ trên **mỗi entry** (100k bản sao prefix), `nameKey: [UInt8]` là 100k mảng heap rời, `var ext` tính lại + `lowercased()` mỗi lần gọi. | Gom `parentPath` lên `DirectoryListing`, intern `ext`, đặt `FlatKeys` 1 lần trên `DirectoryListing` thay vì dựng lại mỗi lần sort. |
| **Sort / Filter / Group** | `rf-core/src/sort.rs` & `rf-mac`: **chỉ sort `Vec<u32>` index**, không bao giờ di chuyển `Entry`; `natural_cmp` zero-alloc; cột đắt (Tag/Path) tính trước thành mảng rank `Vec<u32>` off-thread; chạy nền ngoài main thread. | `BrowserWindowModel.swift:291` chạy `applyEntries()` (`visible` → `filter` → `sorted` → `rebuildSections`) **đồng bộ ngay trên `@MainActor`**; `EntryRules.sorted` dựng lại `FlatKeys` + `paths` rồi `indices.map { entries[$0] }` copy toàn bộ 100k struct. | Đẩy `arrange()` ra `Task.detached` với `arrangeGen: UInt64`; trả về **`order: ContiguousArray<Int32>`** bọc trong `IndexedEntries: RandomAccessCollection` (zero-copy). |
| **UI Virtualization** | Win: GPUI `uniform_list`. Mac: `NSTableView`/`NSCollectionView` kéo lazy `folder.item(row:)` — không đẩy 100k item qua FFI hay copy mảng. | Đã dùng `NSOutlineView` (`FileListView`) + `NSCollectionView` (`FileIconView`) + `ListingDiff` (rất tốt). | Giữ nguyên AppKit views; nối vào `IndexedEntries` để `reloadData` / diff không phải copy 100k struct. |
| **Icon & Thumbnail Cache** | `rf-app/src/image_cache.rs` + `rf-core/src/thumbcache.rs`: LRU bằng `(tick, bytes)` O(1), eviction theo **byte budget** xả 1 mẻ xuống 90%, hủy toàn bộ request đang chạy (`cancel_pending`) khi đổi folder. | `FileIconCache.swift`: `touchThumb`/`touchPathIcon` dùng `Array.firstIndex(of:)` + `remove(at:)` (**O(N) trên `@MainActor`**), **không lưu/hủy `QLThumbnailGenerator.Request`**, evict theo số lượng cứng (`256`). | Sửa LRU sang tick map O(1), chuyển sang byte budget + batch evict về 90%, lưu & `cancel(request)` khi đổi folder / `prepareForReuse`. |
| **Watcher thư mục đang mở** | Giữ nhịp refresh ~750 ms khi folder 100k file bị rename 1,000 lần/s; median frame 2.1 ms, giữ nguyên selection/cursor. | `DirectoryWatcher` (`DirectoryReader.swift:332`) dùng trailing debounce cứng 80 ms (`cancel()` mỗi event) → dễ bị đói (starve) khi có burst liên tục, hoặc re-read 10 lần/s trên folder 100k file. | Đổi sang **adaptive throttle có max-wait**: folder nhỏ 80–120 ms, folder lớn (>20k) khóa nhịp 500–750 ms. |
| **Copy / Move / Replace** | `rf-win/src/fastcopy.rs`: pre-walk lập plan + **gom mọi conflict hỏi 1 lần**; **atomic replace** (copy ra file tạm rồi swap); **multi-thread folder-spreading** (14× nhanh hơn Explorer trên 10k file nhỏ); file ≥ 8 MiB chạy trước; **speed limiter**; WAL journal CRC32 resume sau crash. | `FileOperationQueue.swift`: đã có `COPYFILE_CLONE` APFS (0.16 ms), `rename(2)`, SHA-256 verify, `UndoJournal`, `operations.jsonl`. **Nhưng**: (1) `.replace` đang `fm.trashItem` file đích **trước** khi copy (L823); (2) cross-volume chạy **đơn luồng 1 item/lần** (`COPYFILE_RECURSIVE`); (3) hỏi conflict lắt nhắt giữa job; (4) chưa có speed limit. | Giữ `COPYFILE_CLONE` cho same-volume. Sửa replace sang **atomic temp + `rename`/`renamex_np`**, tách cross-volume sang **pre-flight conflict + multi-thread folder-spreading (4–8 workers) + speed cap**. |
| **Walk / Folder Size / Cloud** | `rf-mac/src/lib.rs:316`: chặn cross-volume (`m.dev() == dev`), chặn symlink, **chặn `SF_DATALESS` (`0x4000_0000`)** để không ép iCloud/File Provider tải về, giới hạn 2 slot đồng thời, DFS bộ nhớ cố định, hỗ trợ cả logical & allocated (`blocks * 512`). | `FileWalk.swift` có `FTS_PHYSICAL \| FTS_XDEV`, nhưng **chưa check `SF_DATALESS`** trong `fts_statp.pointee.st_flags` (dễ hydrate cloud khi walk). `StorageScanEngine`/`StorageTreeRules` đã có foundation tốt (`XF-T35`). | Thêm skip `SF_DATALESS` vào `FileWalk.swift`, thêm concurrency cap + tùy chọn `sizeOnDisk` (`st_blocks * 512`). |
| **Search Index** | `rf-win/src/nameindex.rs` + `usn.rs`: SoA `parent: Vec<u32>`, `name_id: Vec<u32>`, `flags: Vec<u8>` + `NamePool` phẳng (`Vec<u8>` + `off: Vec<u32>` + `IdTable` 4B/slot). 4.8M entry / 490k tên duy nhất = **61 MB RAM**; quét song song trên tập tên duy nhất. | `FilenameIndex.swift`: SQLite3 + B-tree + FTS5 trigram + `FSEventStreamRef` + tiếng Việt không dấu (rất bài bản). Điểm giới hạn ở quy mô triệu file là dung lượng FTS5 & WAL write-lock khi FSEvents bắn dày. | Giữ SQLite làm persistence; bổ sung tùy chọn **in-memory SoA mirror** (thuần Swift hoặc Rust UniFFI ở W6) khi số entry vượt ngưỡng (>250k). |
| **Archives** | `rf-archive` (`rarchive` + `zip` + `sevenz-rust2` + `tar`/`zstdmt` + `hadris-iso`) + `macos/Archives.swift` + `ArchiveDrag.swift`: **duyệt file nén như thư mục**, Space xem Quick Look, kéo 1 file ra Desktop. | `Core/Archive/` nén/giải nén qua CLI (`ditto`/`zip`/`tar`), **chưa duyệt archive như thư mục** trong Browser. | Mở rộng `PaneLocation` hỗ trợ `.archive(path, innerPath)` + Quick Look giải nén lười 1 file + kéo thả `NSFilePromiseProvider`. |
| **Power Features** | `Organizer.swift` (luật tự dọn + dry-run preview + Undo), `DiskUsage.swift` (treemap click xuyên cấp), `GitBar.swift` (branch + badge từng file off-thread), `SpeedTest.swift` (benchmark dựng sẵn), `Ferry` (QUIC LAN Drop). | Đã có `StorageTreeRules` (`XF-T35`), `UndoJournal`, `DropTray`. Chưa có Auto-Organizer, Git status trong Browser, Speed Test tích hợp, LAN Drop. | Ghép Organizer vào `UndoJournal`, nối Treemap vào context menu Browser trên nền `StorageTreeRules`, thêm Git Bar off-thread và Speed Test chống regression. |

---

## 3. Ranh giới giữ Swift vs cân nhắc Rust tĩnh (UniFFI)

Nguyên tắc bắt buộc cho mọi Builder và plan tiếp theo:
1. **Không đụng** 78% app đang là macOS system glue (Notch, WindowManager/HyprTiling, MouseGestures, SmoothScroll, Voice, OCR Vision, DockPreview, IOKit/HID, FinderSync, Settings, Menubar).
2. **Đo trước, tối ưu Swift trước** (W1–W5): mọi nút cổ chai P0/P1 trong Browser đều là lỗi kiến trúc (chạy trên `@MainActor`, copy 100k struct, LRU O(N), copy đơn luồng, trash trước khi copy) — sửa bằng Swift đạt 85–95% lợi ích ngay lập tức với 0 chi phí FFI.
3. **Chỉ mở cổng Rust UniFFI (W6)** nếu và chỉ nếu:
   - Cần duyệt/giải nén **RAR5 / 7z / ISO / UDF** tốc độ gốc mà không muốn cài CLI phụ (`libarchive` thiếu RAR5 write/tốc độ kém `rarchive` 5×–10×).
   - Hoặc cần **LAN Drop đa nền tảng (Mac ↔ Win ↔ Linux)** qua QUIC/TLS 1.3 (`rf-nearby`).
   - Hoặc benchmark trên máy thật chứng minh Swift in-memory SoA `NameIndex` vẫn nghẽn ở mức >2 triệu file.
