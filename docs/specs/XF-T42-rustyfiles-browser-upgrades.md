# XF-T42 — Nâng cấp XFinder Browser theo cơ chế `rustyfiles` (Giữ Swift/AppKit, không rewrite toàn app)

Tham chiếu cơ chế: [`docs/RUSTYFILES_MECHANISMS_2026-12-02.md`](../RUSTYFILES_MECHANISMS_2026-12-02.md).
Quy tắc thực thi: tuân thủ [`BUILDER.md`](../../BUILDER.md) — **mỗi Wave (hoặc sub-wave) là 1 task, 1 worktree, 1 branch `agent/<tool>-XF-T42-<W>`**. Không gộp nhiều Wave vào một phiên Builder.

## Job sentence

Người dùng mở, lọc, sắp xếp, cuộn ảnh, sao chép và quản lý thư mục lớn (10,000–100,000+ tệp) trong XFinder Browser mà giao diện không bao giờ khựng, dữ liệu không bao giờ mất khi thay thế tệp, và có đủ công cụ power-user (duyệt file nén như thư mục, tự dọn thư mục có preview + undo, Git bar, đo hiệu năng tại chỗ).

## Ràng buộc kiến trúc chung (bắt buộc cho mọi Wave)

1. **Giữ nguyên Swift + AppKit/SwiftUI**. Không chuyển toàn bộ XFinder sang Rust.
2. **Tách Pure Rules khỏi AppKit/Darwin**: mọi logic thuần (thuật toán sort/index, lập lịch throttle, kế hoạch evict, kế hoạch copy/spread, rule organizer, phân giải đường dẫn archive) nằm ở `*Rules.swift` (chỉ `import Foundation`), có symlink sang `Tests/` và unit test độc lập.
3. **Mọi file Swift mới** phải đăng ký đủ 4 entry trong `XFinder.xcodeproj/project.pbxproj`.
4. **Mọi chuỗi hiển thị người dùng** dùng tiếng Việt làm key trong `XFinder/Resources/L10n.strings.json` và chỉ thêm qua script **add-only** (không re-serialize toàn bộ file L10n).
5. **Mọi thay đổi hiệu năng** phải chứng minh bằng micro-benchmark / positive control (100,000 entries ở `-O`), không đoán bằng mắt.
6. **Không đổi giá trị mặc định `UserDefaults` cũ** trừ khi spec Wave đó chỉ rõ.
7. **Không install/launch app** trong worktree Builder (`BUILDER.md`). Kết thúc bằng `sh scripts/gate-all.sh` → `GATE: green`.

---

## Bản đồ tổng thể 6 Wave (thứ tự ưu tiên theo ROI)

| Wave | Task ID | Mục tiêu cốt lõi | Độ rủi ro | Phụ thuộc |
|---|---|---|---|---|
| **W1** | `XF-T42-W1` | Off-main `arrange()` + zero-copy `IndexedEntries` + compact `DirectoryListing` (`FlatKeys` & `parentPath` 1 lần, intern `ext`) | Trung bình | Không |
| **W2** | `XF-T42-W2` | `FileIconCache` LRU O(1) + byte budget + hủy `QLThumbnailGenerator.Request` + `DirectoryWatcher` adaptive throttle + `FileWalk` skip `SF_DATALESS` | Thấp | Không (chạy song song W1 được) |
| **W3** | `XF-T42-W3` | `DirectoryReader.list` stream theo batch 512–1024 + cancel cấp syscall + network fast-probe ~2s | Trung bình | Nên sau W1 |
| **W4** | `XF-T42-W4` | `FileOperationQueue`: Atomic Replace (temp + swap) + Pre-flight Conflict batch + Parallel Folder-Spreading cross-volume + Speed Limit (**cần Boss duyệt vì đụng engine thao tác tệp**) | Cao (an toàn dữ liệu) | Không |
| **W5** | `XF-T42-W5a`..`W5d` | `W5a` Archives-as-Folders · `W5b` Auto-Organizer · `W5c` Git Bar + Storage Treemap entry · `W5d` Built-in Speed Test | Thấp–Trung bình | W5a sau W1 |
| **W6** | `XF-T42-W6` | *(Tùy chọn, chỉ mở khi có số đo chứng minh cần)* `libxfinder_core.a` (Rust + UniFFI) cho RAR5/7z/ISO hoặc in-memory SoA `NameIndex` / QUIC LAN Drop | Trung bình | Sau W5a/W5d |

---

## Wave 1 (`XF-T42-W1`) — Off-Main Arrange, Zero-Copy Index Order & Compact Listing

### Hiện trạng đo được trong mã nguồn
- `XFinder/Core/Browser/BrowserWindowModel.swift` (`applyEntries()`, ~L291-299): chạy `visible` → `filter` → `sorted` → `rebuildSections()` **đồng bộ trên `@MainActor`**.
- `XFinder/Core/Browser/DirectoryEntry.swift` (~L12-58, L180-266):
  - Mỗi `DirectoryEntry` lưu `path: String` đầy đủ (trùng prefix 100k lần), `nameKey: [UInt8]` (100k heap array rời), `var ext` gọi `.lowercased()` mỗi lần truy cập.
  - `EntryRules.sorted` dựng lại `FlatKeys` + `paths` từ đầu trên mỗi lần đổi sort rồi `return indices.map { entries[$0] }` copy toàn bộ 100k struct.

### Yêu cầu thiết kế
1. **Zero-copy view `IndexedEntries`**:
   - Định nghĩa `struct IndexedEntries: RandomAccessCollection, Sendable` bọc `(listing: DirectoryListing, order: ContiguousArray<Int32>)` (hoặc `(entries: ContiguousArray<DirectoryEntry>, order: ContiguousArray<Int32>)`).
   - `count == order.count`; `subscript(i)` trả `entries[Int(order[i])]` trong O(1).
   - Mọi thao tác đổi `sort`, `filterText`, `showHidden`, `foldersFirst` chỉ tính mảng `order: ContiguousArray<Int32>` mới — **tuyệt đối không copy mảng 100k `DirectoryEntry`**.
2. **Compact `DirectoryListing`**:
   - Lưu `parentPath: String` 1 lần; bảng `extTable: [String]` interned (tối đa 4096 mục, quá giới hạn không thêm vào bảng để tránh phình do đuôi rác); `flatNameKeys` (`bytes: ContiguousArray<UInt8>`, `starts: ContiguousArray<Int32>`) xây **1 lần duy nhất** khi đọc xong hoặc nạp cache.
   - Giữ tương thích thuộc tính `.path` / `.ext` trên API công khai của `DirectoryEntry` (hoặc helper trên listing/entry) để không làm vỡ 18 file view đang đọc `pane.entries`.
3. **Off-main `arrange()` với generation guard**:
   - Đẩy `visible + filter + sort_indices + group sections` ra `Task.detached(priority: .userInitiated)` với `arrangeGeneration: UInt64` tăng đơn điệu.
   - Chụp snapshot `kindByExt: [String: String]` trước khi rời `@MainActor` (tránh gọi `FileIconCache.shared` từ background).
   - Khi xong, quay về `@MainActor`: nếu `gen != self.arrangeGeneration` → bỏ kết quả cũ; ngược lại swap `order` + `sections` + `listingRevision &+= 1`.
   - Thư mục nhỏ (`<= 1_000` mục) có thể chạy inline đồng bộ để tránh độ trễ hop thread 1 frame khi chuyển folder nhỏ.

### Files allowed
- `XFinder/Core/Browser/DirectoryEntry.swift`
- `XFinder/Core/Browser/DirectoryReader.swift` (chỉ chỗ build `DirectoryListing` / `FlatKeys` / intern `ext`)
- `XFinder/Core/Browser/BrowserWindowModel.swift`
- `XFinder/Core/Browser/BrowserWindowModel+Views.swift`
- `XFinder/Core/Browser/GroupBy.swift`
- `XFinder/Core/Browser/ListingDiskCache.swift` (nếu đổi model listing)
- Các file view trong `XFinder/Views/Browser/` chỉ sửa kiểu nhận `IndexedEntries` nếu cần tối thiểu (`FileListView.swift`, `FileIconView.swift`, `FileGalleryView.swift`, `FileColumnView.swift`).
- File pure mới nếu tách: `XFinder/Core/Browser/IndexedEntries.swift` (+ 4 entry `project.pbxproj` + symlink `Tests/`).
- Unit tests trong `Tests/`.

### Failure cases & Budgets
| Trường hợp | Hành vi bắt buộc |
|---|---|
| Đổi sort 5 lần liên tiếp trên 100k file | Chỉ kết quả của `arrangeGeneration` cuối cùng được áp dụng; các job cũ tự hủy. |
| Gõ filter liên tục (`a` → `ab` → `abc`) | Main thread không bị block (> 16 ms = fail); kết quả khớp đúng `abc`, không lóe kết quả `a` cũ. |
| Đổi folder khi `arrange` cũ đang chạy | `navigate(to:)` tăng `arrangeGeneration` và hủy `arrangeTask`; không ghi đè listing folder mới. |
| Folder có 5,000 extension ngẫu nhiên (hash) | Bảng intern `ext` bị chặn cứng tại 4,096 mục, không leak RAM. |
| Budget (-O, 100,000 entries) | Main-thread cost khi đổi sort/filter: **< 4 ms**; tổng thời gian sort off-main: **≤ 45 ms**; bộ nhớ listing giảm **≥ 30%** so với baseline trước sửa. |

---

## Wave 2 (`XF-T42-W2`) — `FileIconCache` O(1) LRU + Cancel QuickLook + Adaptive Watcher + `SF_DATALESS`

### Hiện trạng đo được trong mã nguồn
- `XFinder/Core/Browser/FileIconCache.swift`:
  - `touchThumb` (L152) & `touchPathIcon` (L133): `Array.firstIndex(of:)` + `remove(at:)` = O(N) trên `@MainActor`.
  - `thumbnail(forPath:...)` (L68-97): không giữ handle `QLThumbnailGenerator.Request`, không có API hủy khi rời folder hay khi cell bị reuse.
  - Eviction theo số lượng cố định (`thumbCapacity = 256`), không tính byte thực.
- `XFinder/Core/Browser/DirectoryReader.swift` (`DirectoryWatcher`, L332-366): trailing debounce cứng `0.08 s`, không có max-wait và không thích ứng theo kích thước folder.
- `XFinder/Core/FileWalk.swift` (L19-39): có `FTS_PHYSICAL | FTS_XDEV`, chưa kiểm tra `SF_DATALESS` (`0x4000_0000`) trong `st_flags`.

### Yêu cầu thiết kế
1. **Pure `IconCacheRules.swift`** (Foundation-only, test độc lập):
   - Tính chi phí byte của thumbnail (`pixelWidth * pixelHeight * 4`, tối thiểu 4 KiB).
   - Thuật toán `evictionVictims(items: [(key, tick, bytes)], totalBytes: Int, budgetBytes: Int) -> [Key]`: khi `totalBytes > budgetBytes`, chọn các key có `tick` nhỏ nhất đến khi tổng còn `<= budgetBytes * 9 / 10` (batch eviction tránh sort lặp mỗi frame).
2. **Nâng cấp `FileIconCache.swift`**:
   - Thay `thumbOrder: [String]` / `pathIconOrder: [String]` bằng map lưu `(image: NSImage, tick: UInt64, bytes: Int)`; hit chỉ tăng `clock &+= 1` (**O(1)**).
   - Đặt `thumbBudgetBytes = 96 * 1024 * 1024` (tôn trọng `relieve(_ plan: PressureRules.Plan)` khi áp lực bộ nhớ).
   - Lưu `inFlightRequests: [String: QLThumbnailGenerator.Request]` (nhóm thêm theo `scopeID: UUID` của pane/load).
   - Cung cấp `cancelThumbnail(key:)` (gọi trong `prepareForReuse` của `IconItem` / cell) và `cancelAllPending(scope:)` (gọi khi `PaneState.navigate(to:)` / đóng tab) → gọi `QLThumbnailGenerator.shared.cancel(req)`.
3. **Pure `WatcherThrottleRules.swift` + cập nhật `DirectoryWatcher`**:
   - Chọn cửa sổ theo số entry đang mở của thư mục: `< 5_000` → debounce 80 ms, max-wait 250 ms; `5_000 ..< 25_000` → throttle 300 ms; `>= 25_000` → throttle 700 ms.
   - Đảm bảo không bị đói (starvation): event liên tục mỗi 20 ms trong 5 giây vẫn phải bắn callback đều đặn theo chu kỳ max-wait/throttle.
4. **Chặn hydrate cloud trong `FileWalk.swift`**:
   - Nếu `info == FTS_D` hoặc `info == FTS_F` và `(ent.pointee.fts_statp?.pointee.st_flags ?? 0) & UInt32(SF_DATALESS) != 0`: gọi `fts_set(fts, ent, FTS_SKIP)` (nếu là dir), tăng bộ đếm/gọi callback `onDataless` (default no-op để giữ backward compatibility), không mở/không cộng dữ liệu chưa tải.
   - Thêm tùy chọn `onDisk: Bool = false` vào `totalSize` (dùng `Int64(st_blocks) * 512` khi `onDisk == true`).

### Files allowed
- `XFinder/Core/Browser/FileIconCache.swift`
- `XFinder/Core/Browser/IconCacheRules.swift` (mới + `project.pbxproj` + symlink `Tests/`)
- `XFinder/Core/Browser/WatcherThrottleRules.swift` (mới + `project.pbxproj` + symlink `Tests/`)
- `XFinder/Core/Browser/DirectoryReader.swift` (chỉ phần `DirectoryWatcher`)
- `XFinder/Core/Browser/DirectoryLoadCoordinator.swift` (truyền entryCount cho watcher throttle)
- `XFinder/Core/Browser/BrowserWindowModel.swift` (gọi `cancelAllPending(scope:)` khi đổi folder / đóng pane)
- `XFinder/Views/Browser/FileIconView.swift`, `FileListView.swift`, `FileGalleryView.swift` (chỉ gọi `cancelThumbnail` ở `prepareForReuse` và truyền `scopeID`)
- `XFinder/Core/FileWalk.swift`
- Unit tests trong `Tests/`.

### Failure cases & Budgets
| Trường hợp | Hành vi bắt buộc |
|---|---|
| Cuộn nhanh qua 2,000 ảnh rồi dừng lại | Request của các cell đã rời màn hình bị cancel; ảnh ở viewport hiện ra ngay không bị xếp hàng sau ảnh cũ. |
| Đổi thư mục giữa lúc đang nạp thumbnail | Toàn bộ `QLThumbnailGenerator.Request` của scope cũ bị hủy; callback tới muộn không gán nhầm ảnh vào cell mới. |
| Rename 1,000 file/giây liên tục trong 5 giây ở folder 100k file | Watcher không starve, bắn refresh đều mỗi ~700 ms; không bắn 50 lần/giây. |
| `FileWalk.walk` chạm thư mục iCloud dataless (`SF_DATALESS`) | Bỏ qua bằng `FTS_SKIP`, không kích hoạt tải về từ cloud. |
| `touchThumb` 100,000 lần | Thời gian O(1), tổng < 10 ms. |

---

## Wave 3 (`XF-T42-W3`) — Streaming `getattrlistbulk` & Network Volume Fast-Probe

### Hiện trạng đo được trong mã nguồn
- `XFinder/Core/Browser/DirectoryReader.swift` (`list(_:)`, L50-105): chạy `getattrlistbulk(2)` tới hết toàn bộ thư mục mới trả `Result<[DirectoryEntry], DirectoryReadError>`. Không check cancel giữa các lần gọi `getattrlistbulk`.

### Yêu cầu thiết kế
1. Thêm overload `DirectoryReader.stream(_ path: String, batchSize: Int = 512, isCancelled: @Sendable () -> Bool, onBatch: @Sendable ([DirectoryEntry]) -> Void) -> Result<Int, DirectoryReadError>` (giữ nguyên `list(_:)` làm wrapper gọi `stream` để không gãy caller cũ).
2. Sau mỗi lần `getattrlistbulk` trả batch (hoặc gom đủ `batchSize`): kiểm tra `isCancelled()` — nếu hủy, đóng `dirfd` và thoát ngay với `.failure(.other(ECANCELED))`.
3. `DirectoryLoadCoordinator`:
   - Khi thư mục không có trong `ListingDiskCache` (hoặc cache miss/stale trên thư mục lớn > 5,000 mục / ổ mạng): giao batch đầu tiên ngay sau ≤ 50 ms để UI hiện dữ liệu tức thì, sau đó merge các batch tiếp theo theo nhịp ~100–150 ms cho đến `isFinal == true`, rồi lưu `ListingDiskCache`.
   - Kiểm tra `statfs(path, &st)` → nếu `(st.f_flags & UInt32(MNT_LOCAL)) == 0`: chạy probe có timeout 2.0 s trên background queue trước khi mở `getattrlistbulk` để báo `.timedOut` nhanh cho SMB/NAS đang ngủ.

### Files allowed
- `XFinder/Core/Browser/DirectoryReader.swift`
- `XFinder/Core/Browser/DirectoryLoadCoordinator.swift`
- `XFinder/Core/Browser/LoadCoordinatorRules.swift`
- `XFinder/Core/Browser/BrowserWindowModel.swift` (nhận partial delivery mà không giật spinner)
- Unit tests trong `Tests/`.

### Failure cases & Budgets
| Trường hợp | Hành vi bắt buộc |
|---|---|
| User bấm Back khi mới đọc được 5% folder 200k file | Syscall loop dừng ở batch kế tiếp (< 5 ms), đóng `dirfd`, không leak file descriptor. |
| SMB share đã mất kết nối | Trả lỗi `.timedOut` trong ~2 s, UI không treo, các tab khác không bị ảnh hưởng. |
| Folder có sẵn cache nóng hợp lệ | Vẫn giao tức thì từ cache như cũ, không chớp màn hình trắng. |

---

## Wave 4 (`XF-T42-W4`) — Safe Atomic Replace, Pre-Flight Conflict & Parallel Cross-Volume Copy

> **LƯU Ý QUAN TRỌNG (`BUILDER.md` §3):** `FileOperationQueue.swift` thuộc nhóm file thao tác dữ liệu/xóa tệp nhạy cảm — cần **Owner/Boss xác nhận mở khóa phạm vi** trước khi Builder chạy, và bắt buộc chạy test với positive control (file đích cũ, giả lập hủy giữa chừng, giả lập mất quyền).

### Hiện trạng đo được trong mã nguồn
- `XFinder/Core/Browser/FileOperationQueue.swift`:
  - L823: `.replace` gọi `fm.trashItem(at: destinationPath)` **trước** khi copy nguồn sang! Hủy giữa chừng / lỗi đĩa làm mất file cũ khỏi vị trí đích.
  - L11 & L1168: 1 job chạy tuần tự, cross-volume copy thư mục lớn dùng 1 lần `copyfile(..., COPYFILE_RECURSIVE)` đơn luồng → rất chậm với 10,000 file nhỏ sang SSD ngoài/NAS.
  - L818: `resolveConflictIfNeeded` dừng hỏi từng file giữa chừng.

### Yêu cầu thiết kế
1. **Atomic Replace (áp dụng cho cả same-volume lẫn cross-volume)**:
   - Không bao giờ xóa/trash `destinationPath` trước khi bản mới ghi xong.
   - Tạo đường dẫn tạm ẩn cùng thư mục đích: `.<name>.xfinder-tmp-<shortUUID>`.
   - Copy/clone vào đường dẫn tạm → (nếu cross-volume move: verify SHA-256 trước) → thực hiện hoán đổi atomic bằng `renamex_np(tmp, dst, UInt32(RENAME_SWAP))` rồi mới `trashItem(tmp)` (giờ đang chứa bản cũ, giúp vẫn Undo/khôi phục từ Trash được!). Nếu filesystem không hỗ trợ `RENAME_SWAP` (`ENOTSUP`, ví dụ FAT32/exFAT/SMB), fallback sang `rename(tmp, dst)` (atomic overwrite POSIX).
   - Nếu hủy hoặc lỗi trước khi swap: xóa `tmp`, **file đích cũ còn nguyên 100%**.
2. **Pre-flight Plan & Batch Conflict Resolution (`CopyPlanRules.swift` mới, pure Foundation)**:
   - Trước khi ghi byte đầu tiên của một batch copy/move: quét trước danh sách đích bị trùng tên → tổng hợp toàn bộ conflict vào 1 danh sách để UI hiện 1 lần (cho chọn Replace / Skip / Keep Both cho từng mục hoặc Apply to All).
3. **Parallel Folder-Spreading Copy cho Cross-Volume**:
   - **Same-volume APFS**: giữ nguyên đường `COPYFILE_CLONE` (đã đo 0.16 ms / 256 MiB) và `rename(2)` cho move.
   - **Cross-volume**: pre-walk thành danh sách `(src, dst, size, parentDir)` phẳng; tạo trước toàn bộ thư mục đích; sắp xếp lịch trong `CopyPlanRules.schedule(jobs:)`:
     - File lớn (`>= 8 MiB`) đẩy trước để giữ băng thông.
     - File nhỏ (`< 8 MiB`) trộn vòng tròn theo `parentDir` (**folder-spreading**) để các worker ghi vào các thư mục khác nhau, tránh lock thư mục trên filesystem đích.
     - Chạy bằng `withTaskGroup` giới hạn **4–8 worker** (adaptive: 4 cho USB/SMB, 8 cho NVMe/SSD ngoài).
4. **Speed Limiter (tùy chọn MB/s trong UI tiến trình)**:
   - Token-bucket chia sẻ giữa các worker trong `JobControl`; trong callback `COPYFILE_PROGRESS`, nếu tốc độ vượt hạn mức thì sleep đoạn ngắn (≤ 200 ms, vẫn nhạy với pause/cancel).

### Files allowed
- `XFinder/Core/Browser/CopyPlanRules.swift` (mới, pure Foundation + `project.pbxproj` + symlink `Tests/`)
- `XFinder/Core/Browser/FileOperationRules.swift`
- `XFinder/Core/Browser/FileOperationQueue.swift`
- `XFinder/Views/Browser/ConflictSheet.swift` (nâng cấp hỗ trợ bảng danh sách pre-flight conflict)
- `XFinder/Views/Browser/OperationsPanelView.swift` (thêm control giới hạn tốc độ nếu bật)
- Unit tests + integration test trên thư mục tạm `/tmp/xf-*/` (không chạm dữ liệu người dùng).

### Failure cases & Budgets
| Trường hợp | Hành vi bắt buộc |
|---|---|
| Replace file 100 MB, bấm Cancel ở 50% | File `.xfinder-tmp-*` bị dọn sạch; file đích ban đầu **nguyên vẹn byte-for-byte** (test positive control bắt buộc). |
| Replace trên volume không hỗ trợ `RENAME_SWAP` (exFAT/SMB) | Fallback `rename(tmp, dst)` sạch, không crash, không để rác `.xfinder-tmp-*`. |
| Copy 5,000 file nhỏ qua volume khác (100 thư mục) | Nhanh hơn baseline đơn luồng **≥ 3×**; không file nào mất, đủ quyền/mtime. |
| Đặt Speed Limit = 10 MB/s rồi bấm Cancel | Hủy trong < 300 ms (không bị treo trong `sleep`). |
| Crash giữa chừng khi đang ghi 100 file | Mở lại đọc `operations.jsonl` nhận diện job dang dở, dọn file `.xfinder-tmp-*` mồ côi. |

---

## Wave 5 (`XF-T42-W5a` .. `W5d`) — 4 Sub-wave Tính năng Power-User

Mỗi sub-wave làm ở **1 branch/worktree riêng**:

### `XF-T42-W5a` — Archives as Folders (Duyệt file nén như thư mục + kéo 1 file ra ngoài)
- **Cơ chế**:
  - Thêm `enum PaneLocation: Hashable, Sendable { case disk(String), archive(archivePath: String, innerPath: String) }`.
  - Pure `ArchiveTreeRules.swift`: xây danh mục ảo (thư mục + tệp con theo từng cấp `innerPath`) từ danh sách entry phẳng của file nén; chặn path traversal (`..`, đường dẫn tuyệt đối) theo đúng `ArchiveSafetyRules.swift` có sẵn.
  - Giai đoạn Swift thuần dùng `libarchive` (hoặc `/usr/bin/bsdtar` / `SystemArchiveReader.swift` hiện có) cho `.zip`, `.tar`, `.tar.gz`, `.tar.xz`, `.tar.zst`, `.7z`, `.iso` (nếu cần tốc độ RAR5 cực đại → cắm backend W6 sau mà không phải sửa UI).
  - Double-click file nén mở như thư mục; Space (Quick Look) giải nén lười **đúng 1 file đó** vào thư mục tạm có LRU dọn khi đóng tab; kéo thả từ trong archive ra Finder/Desktop dùng `NSFilePromiseProvider`.
- **Files allowed**: `XFinder/Core/Archive/ArchiveTreeRules.swift` (mới), `SystemArchiveReader.swift`, `BrowserWindowModel.swift`, `BrowserWindowModel+Go.swift`, `BrowserWindowModel+Preview.swift`, `DragDropCoordinator.swift`, `LocationBarView.swift`, `PathBarView.swift`, `project.pbxproj`, `Tests/`.

### `XF-T42-W5b` — Folder Auto-Organizer (Luật dọn thư mục + Dry-Run Preview + Undo)
- **Cơ chế**:
  - Pure `FolderOrganizerRules.swift`: rule gồm điều kiện (`nameContains`, `regex`, `extensions`, `kind`, `minSize/maxSize`, `olderThanDays`) + 1 hành động (`moveTo(folder)`, `moveByTemplate("{year}/{month}")`, `rename`, `trash`).
  - Luôn sinh `OrganizePlan` (danh sách bước + xung đột + mục bỏ qua) để hiện **Preview Sheet** trước khi bấm Áp dụng.
  - Bất biến an toàn: **không bao giờ ghi đè** (tự đánh số nếu trùng), **không bao giờ xóa vĩnh viễn** (chỉ đưa vào Trash), thực thi qua `FileOperationQueue` để tự động ghi vào `UndoJournal` (`⌘Z` hoàn tác cả đợt).
  - Rule tự động chạy nền mặc định **TẮT** (tôn trọng nguyên tắc "nhãn chi phí khi rảnh" của XFinder).
- **Files allowed**: `XFinder/Core/Browser/FolderOrganizerRules.swift` (mới), `FolderOrganizerStore.swift` (mới), `XFinder/Views/Browser/FolderOrganizerSheet.swift` (mới), nối nút vào `BrowserCommands.swift` / `BrowserContextMenu.swift`, `L10n` (add-only script), `project.pbxproj`, `Tests/`.

### `XF-T42-W5c` — Git Status Bar + Browser Entry tới Storage Treemap
- **Cơ chế**:
  - **Git Status**: `GitStatusProvider.swift` (off-thread, phát hiện `.git` ngược lên tối đa 16 cấp, không chạy trên ổ mạng; gọi `git status --porcelain=v1 -z -b --no-optional-locks` với timeout 2s, cancel khi rời folder). Hiện thanh nhỏ trên status/header bar (branch + số file modified/staged/untracked) và badge màu tùy chọn trên cột tên/Git.
  - **Storage Treemap trong Browser**: **không viết lại scanner** — tái sử dụng thẳng `XFinder/Core/Storage/StorageScanEngine.swift` + `StorageTreeRules.swift` (`XF-T35`), thêm hành động chuột phải *"Phân tích dung lượng thư mục này"* trong `BrowserContextMenu.swift` mở chế độ xem Treemap (thuật toán squarified treemap thuần trong `TreemapLayoutRules.swift`) click xuyên cấp ngay trong cửa sổ/sheet.
- **Files allowed**: `XFinder/Core/Browser/GitStatusRules.swift` (mới), `GitStatusProvider.swift` (mới), `XFinder/Core/Storage/TreemapLayoutRules.swift` (mới), `XFinder/Views/Browser/TreemapView.swift` (mới), `BrowserContextMenu.swift`, `StatusBarView.swift`, `FileListView.swift`, `L10n` (add-only), `project.pbxproj`, `Tests/`.

### `XF-T42-W5d` — Built-in Browser Speed Test (Chống tụt hiệu năng)
- **Cơ chế**:
  - Tạo thư mục tạm riêng trong `NSTemporaryDirectory()/xfinder-speedtest-<uuid>` (luôn dọn sạch trong `defer` dù bị cancel/crash), chạy 4 bài đo lặp được trên máy thật:
    1. Liệt kê 10,000 file (`DirectoryReader.list` `getattrlistbulk`).
    2. Lọc + Sắp xếp 100,000 entry trong RAM (`EntryRules` / `IndexedEntries`).
    3. Sao chép 1,000 file nhỏ qua nhiều thư mục (`FileOperationQueue`).
    4. Tìm kiếm trên `FilenameIndex` (nếu đang bật).
  - Xuất bảng ms / MB/s / items/s + copy Markdown để so sánh giữa các bản build.
- **Files allowed**: `XFinder/Core/Browser/BrowserSpeedTest.swift` (mới), `XFinder/Views/Browser/BrowserSpeedTestSheet.swift` (mới), nút mở trong `BrowserSettingsWindow.swift`, `L10n` (add-only), `project.pbxproj`, `Tests/`.

---

## Wave 6 (`XF-T42-W6`) — *(Tùy chọn)* Targeted Rust Core via UniFFI

**Điều kiện kích hoạt (gate):** Chỉ triển khai sau khi W1–W5d đã xong và đo bằng `BrowserSpeedTest` thấy một trong 3 nhu cầu sau thực sự cần thiết:
1. Duyệt & giải nén **RAR5 / 7z / ISO / UDF** tốc độ gốc (nhúng `rarchive` + `zip` + `sevenz-rust2` + `hadris-iso`).
2. `FilenameIndex` trên máy > 1.5 triệu file có độ trễ tìm kiếm > 50 ms hoặc SQLite WAL bị nghẽn → thay lớp tìm kiếm nóng bằng in-memory SoA `NamePool` (`pool: Vec<u8>` + `off: Vec<u32>` + `rayon`).
3. Tính năng **LAN Drop đa nền tảng (Mac ↔ Windows ↔ Linux)** qua `mdns-sd` + `quinn` (QUIC/TLS 1.3 + `blake3`).

**Contract kỹ thuật nếu mở W6** (mô phỏng y nguyên `rustyfiles/crates/rf-mac` + `macos/build.sh`):
- Đặt crate tại `rust/xfinder-core/` (không ảnh hưởng build Swift bình thường nếu feature flag tắt).
- Export object kiểu lazy-row qua **UniFFI** (`#[derive(uniffi::Object)]`), build `libxfinder_core.a` (arm64), sinh `XFinderCore.swift` + `xfinder_coreFFI.h` + `module.modulemap`.
- **Tuyệt đối không** đẩy mảng 100k struct qua FFI; mọi truy vấn đi theo từng dòng hiển thị `item(row: UInt32)` hoặc tập hit đã giới hạn (`limit <= 200`).

---

## Prompt mẫu giao ngay cho Builder Agent (copy nguyên khối)

```text
Đọc lần lượt:
1. BUILDER.md
2. docs/RUSTYFILES_MECHANISMS_2026-12-02.md
3. docs/specs/XF-T42-rustyfiles-browser-upgrades.md

Thực hiện DUY NHẤT Wave: <XF-T42-W1 | XF-T42-W2 | XF-T42-W3 | XF-T42-W4 | XF-T42-W5a | XF-T42-W5b | XF-T42-W5c | XF-T42-W5d>.

Yêu cầu bắt buộc trước khi code:
- Kiểm tra branch hiện tại phải là `agent/<tool>-<TASK-ID>` (không làm trên main).
- Lập plan chi tiết theo đúng mục "Files allowed" và "Failure cases & Budgets" của Wave được giao.
- Tách logic thuần ra `*Rules.swift` (Foundation-only, có symlink vào `Tests/` + unit test + positive control).
- Đăng ký đủ 4 entry trong `project.pbxproj` cho mỗi file mới; mọi chuỗi UI đi qua script add-only L10n.
- Chạy `export XF_ROOT="$(git rev-parse --show-toplevel)" && export XF_OUT="/tmp/xf-$(basename "$XF_ROOT")" && sh scripts/gate-all.sh` và dán đủ report đúng mẫu `BUILDER.md`.
- Không install/launch app, không push/merge.
```
