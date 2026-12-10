# Kế Hoạch Triển Khai Chi Tiết: Phân Hệ `DeviceHub` (Liên Kết Thiết Bị) Cho XFinder

> **Tài liệu nguồn (100% sạch GPL-3.0):**
> - [00_MASTER_BLUEPRINT_VI.md](file:///Users/wolong/.gemini/antigravity/prompt/ferret_analysis/00_MASTER_BLUEPRINT_VI.md)
> - [01_WIRE_PROTOCOL_AND_CRYPTO_SPEC.md](file:///Users/wolong/.gemini/antigravity/prompt/ferret_analysis/01_WIRE_PROTOCOL_AND_CRYPTO_SPEC.md)
> - [02_FEATURES_AND_STATE_MACHINES_SPEC.md](file:///Users/wolong/.gemini/antigravity/prompt/ferret_analysis/02_FEATURES_AND_STATE_MACHINES_SPEC.md)
> - [03_UI_UX_AND_XFINDER_INTEGRATION_SPEC.md](file:///Users/wolong/.gemini/antigravity/prompt/ferret_analysis/03_UI_UX_AND_XFINDER_INTEGRATION_SPEC.md)
> - [04_CRAFT_ANYTHING_CLEANROOM_REPORT.md](file:///Users/wolong/.gemini/antigravity/prompt/ferret_analysis/04_CRAFT_ANYTHING_CLEANROOM_REPORT.md)
>
> **Đích tích hợp:** `/Users/wolong/github/XFinder` (macOS 14+, Swift 6 strict concurrency, SwiftUI + AppKit, `arm64`, classic hand-authored `XFinder.xcodeproj/project.pbxproj`, pure unit test package `Tests/Package.swift`).  
> **Quy ước nhánh & triển khai:** Khi bắt tay code, tạo nhánh mới `git switch -c agent/<tool>-device-hub` (tuyệt đối không commit trực tiếp lên `main`, không `git add -A`, sao chép file plan này vào `XFinder/docs/specs/XF-DEVICE-HUB.md`).

---

## 1. Quyết Định Kiến Trúc Cốt Lõi (ADR — Khớp 100% Gen Của XFinder)

### ADR-01: Zero External Dependencies — Không Kéo Thêm SwiftPM Package Ngoài
- **Thực tế đo được từ `XFinder.xcodeproj/project.pbxproj` và `Tests/Package.swift`:** Toàn bộ XFinder đang có **0 SwiftPM dependency ngoài**; `Tests/Package.swift` là gói Foundation thuần chạy ~1.190 unit test trong ~7 giây bằng cách symlink các file `*Rules.swift` vào `Tests/XFinderLogicTests/`.
- **Giải pháp:**
  1. **Tầng Proto3 (`ProtoWireCodec.swift`, ~220 dòng Foundation thuần):** Tự viết bộ mã hóa/giải mã Proto3 chuẩn wire (`varint`, `zigzag sint32/64`, `fixed32/64`, `length-delimited bytes/string/submessage`) + các struct Swift `Sendable` khớp 100% số trường (field tag) của 20 file MIT `.proto`. Compile trực tiếp trong cả `XFinder.xcodeproj` lẫn `Tests/XFinderLogicTests/` mà không phải sửa `project.pbxproj` để gắn SPM!
  2. **Tầng Mật Mã (`NoiseXXStateMachine.swift`, ~240 dòng dùng `CryptoKit` có sẵn của macOS 14+):** `Curve25519.KeyAgreement` + `ChaChaPoly` + `SHA256` + `HMAC<SHA256>` (và `P256` + `AES.GCM` cho Quick Share). Đối chứng byte-for-byte với bộ vector chuẩn `cacophony` trong unit test!
  3. **Tầng Mạng & Video/Audio:** Dùng hoàn toàn framework chính chủ Apple: `Network.framework` (`NWListener`, `NWBrowser`, `NWConnection`, `NWPathMonitor`), `VideoToolbox`, `CoreMedia`, `AVFoundation`, `ScreenCaptureKit`, `CloudKit`.

### ADR-02: Chiến Lược Lai 2 Đường (Giải Quyết Triệt Để Cả Android/Desktop Lẫn Rào Chắn iOS)
- **Đường 1 — Giao Thức Dây Ferret v1 (MIT):** Chạy trên LAN/VPN (`47640/tcp` + `47642..47649/tcp`, UDP `239.255.70.84:47641` header `"FRT\x01"`, Bonjour `_ferret._tcp` TXT `v/id/n/p/f`).
  - *Kết quả:* XFinder Mac nói chuyện mượt ngay ngày đầu với app **Ferret chính thức trên Android, iOS (TestFlight), Windows, Linux** — không cần đợi viết app mobile riêng mới test được.
- **Đường 2 — Lớp Khử Ma Sát Riêng Cho iOS (Vượt 4 Bức Tường Sandbox iOS):**
  - **File Mac $\to$ iPhone (không cần mở app iOS):** Nâng cấp [QuickShareController.swift](file:///Users/wolong/github/XFinder/XFinder/Core/QuickShareController.swift) sửa lỗi đọc toàn bộ file vào RAM (OOM) $\to$ streaming 256 KiB + HTTP `Range` resume để Safari/iPhone tải file nhiều GB ổn định.
  - **File iPhone $\to$ Mac (tải tiếp khi khóa màn hình):** Cài đặt endpoint **`UploadTicket` + `LocalSend v2` HTTPS (`53317`)** để `nsurlsessiond` (`URLSessionConfiguration.background`) trên iOS đẩy file nền tới xong ngay cả khi thoát app.
  - **Clipboard Mac ↔ iPhone (vượt trần 1 MB của `NSUbiquitousKeyValueStore`):** Nâng cấp [CloudSyncController.swift](file:///Users/wolong/github/XFinder/XFinder/Core/CloudSyncController.swift) sang tùy chọn `CloudKit Private DB` (`CKRecord` + `CKAsset` + `CKSubscription` khi build có entitlement Apple Developer trả phí; giữ trung thực báo `chưa cấu hình` khi build tự ký) + thiết kế chuẩn bị cho iOS Companion nhẹ (**Custom Keyboard Extension** dán lịch sử không bật popup `"Allow Paste?"`, **`UIPasteControl`**, **Back Tap / Action Button AppIntent**, **Share Extension background `URLSession`**).

### ADR-03: Tái Sử Dụng 100% Hạ Tầng XFinder Hiện Hữu (Không Trùng Lặp)
- **Một công tắc duy nhất (`FeatureCatalog` + `FeatureHub`):** `FeatureID.deviceHub`, khóa `deviceHub.enabled`, **`defaultOn: false`**, nhóm `FeatureGroup.connect`, `idle: .timerWhileActive` (tắt ở trang, ở `Tắt tất cả`, hoặc ở gói `Yên tĩnh` là đóng ngay 100% socket TCP/UDP/mDNS/WS $\to$ `~0%` CPU khi tắt).
- **Clipboard:** Nối thẳng vào [ClipboardManager.swift](file:///Users/wolong/github/XFinder/XFinder/Core/ClipboardManager.swift) — giữ nguyên `sensitiveTypeKeywords`, `SecretApps.fragments`, khay `⌘⇧V` và trang Clipboard trên Notch.
- **Shelf $\to$ Khay thả Notch:** Không tạo Shelf rời thứ 2 — gắn dải chip thiết bị đang kết nối ngay trong Khay thả Notch (`DropTray`) để kéo file thả thẳng sang điện thoại.
- **LiveActivity trên Notch:** Cuộc gọi đến, mã ghép đôi 6 số, tiến độ truyền file (`level: 0...1`), và băng rôn bảo mật *"Pixel 7 đang điều khiển máy Mac · Dừng"* hiển thị thẳng trên Dynamic Island / Notch qua [LiveActivity.swift](file:///Users/wolong/github/XFinder/XFinder/Core/Notch/LiveActivity.swift).
- **Menu chuột phải Finder:** Mở rộng [FinderSync.swift](file:///Users/wolong/github/XFinder/XFinder/FinderSyncExtension/FinderSync.swift) thêm `"Gửi tới thiết bị qua XFinder"` gọi `xfinder://device-send?path=...`.

---

## 2. Bảng Toàn Bộ Tình Huống Lỗi Phải Xử Lý (XFinder Hard Rule #11 — Viết Trước Khi Code)

Mỗi tình huống dưới đây đều có nhánh xử lý tường minh trong mã nguồn và test tương ứng:

| # | Tình huống lỗi / Biên | Hành vi bắt buộc trong XFinder |
|---|---|---|
| F1 | Công tắc `deviceHub.enabled == false` (hoặc bị gạt tắt giữa lúc đang truyền file / bật gói `Yên tĩnh`) | Từ chối khởi chạy mọi `NWListener`/`NWBrowser`/UDP/WS; nếu đang chạy thì gửi `Goodbye(SHUTDOWN)` tới mọi peer, hủy sạch transfer đang mở (xóa file `.part`), đóng tất cả socket trong `< 200ms`. |
| F2 | Chưa cấp quyền **Local Network** trên macOS (hoặc bị chặn bởi MDM / Firewall) | Bắt lỗi `NWListener`/`NWBrowser` `.waiting(let err)` / `kDNSServiceErr_PolicyDenied`, hiển thị trạng thái trung thực *"Chưa có quyền Mạng cục bộ"* kèm nút mở `System Settings → Privacy & Security → Local Network` (không báo xanh giả). |
| F3 | Cổng `47640/tcp` đã bị chiếm (ví dụ đang mở Ferret gốc hoặc tài khoản macOS thứ 2 đang chạy XFinder) | Tự động dò tuần tự `47642..47649/tcp`, ghi rõ cổng thực tế đang lắng nghe vào TXT/SRV của mDNS, gói UDP `Announce`, `PairingOffer`, và hiện thông số cổng trên trang `DeviceHubDetailView`. Nếu hết dải thì báo lỗi cụ thể `lastError`. |
| F4 | Ổ đĩa máy Mac không đủ dung lượng nhận file/thư mục | Kiểm tra `volumeAvailableCapacityForImportantUsageKey` (tính cả purgeable space) **trước khi nhận byte đầu tiên**. Nếu `totalBytes > available` $\to$ trả `TransferAnswer(accepted: false, reason: .storage, offset: available)` và hiện *"Cần X GB, ổ đĩa còn trống Y GB"*. |
| F5 | Sai mã băm `SHA-256` hoặc file nguồn bị sửa/xóa giữa chừng | Xóa ngay tệp `.part` hỏng (không bao giờ để tệp lỗi trong `~/Downloads/XFinder`), trả `FileVerified(ok: false, reason: .checksum)` và hiện nút **Thử lại**. |
| F6 | Rớt Wi-Fi hoặc máy Mac ngủ giữa lúc đang truyền file lớn | Chuyển trạng thái thiết bị sang `Đang kết nối lại…`, giữ tệp `.part` + `transfer_id` + `(file_index, offset)`. Backoff quay số lại `1s → 3s → 10s → 30s → 180s`. Khi kết nối lại gửi `ResumeRequest` tiếp tục đúng byte bị ngắt. |
| F7 | Tên tệp / đường dẫn thư mục độc hại từ mạng (`../`, `/etc/passwd`, `CON`, `NUL`, ký tự Bidi `U+202E`, symlink) | Bộ lọc thuần `HubDropRules.sanitizeRelativePath` tách bỏ ký tự điều khiển & Bidi override, chặn tuyệt đối mọi thành phần leo ra ngoài thư mục nhận (từ chối toàn bộ offer với `DECLINE_REASON_INVALID`), bỏ qua symlink/`.DS_Store`, đổi tên chống ghi đè `name (1).ext` / `Folder (2)` không bao giờ trộn vào thư mục cũ. |
| F8 | Vòng lặp dội ngược Clipboard (Echo Loop) cho cả Text lẫn Ảnh | Mọi clip nhận từ mạng trước khi ghi vào `NSPasteboard.general` phải nạp `SHA256(kind || bytes)` vào bộ chặn `ClipboardManager.suppressOutboundEcho(hash:ttl: 15s)`. Cả Text lẫn Ảnh không bao giờ bắn ngược lại. |
| F9 | Copy từ Password Manager (`1Password`, `Bitwarden`, `Apple Passwords`, `ConcealedType`, `TransientType`) | Mặc định chặn gửi (`sensitive = true` bỏ qua). Nếu user cố tình bật `Include passwords`, đánh dấu `sensitive = true`, `expires_in_ms = 120_000`, cấm lưu vào SQLite `ClipboardManager.history` và xóa khỏi RAM sau đúng 2 phút. |
| F10 | Thiết bị iPhone đang đóng app / khóa màn hình | Không báo lỗi đỏ; hiển thị đúng sự thật *"Kết nối khi mở ứng dụng trên iPhone"*. Tự động đề xuất 2 đường dự phòng ngay trên thẻ thiết bị: **Gửi qua mã QR (Quick Share)** hoặc **Đồng bộ iCloud** (nếu đã cấu hình). |
| F11 | VPN công ty nuốt route LAN hoặc Wi-Fi quán cà phê bật Client Isolation | **Chẩn đoán kết nối (`Connection Doctor`)** chạy kiểm tra giao diện mạng + `route -n get <peer_ip>` (phát hiện `utun*` cướp đường LAN) + kiểm tra trạng thái không thấy bất kỳ peer nào $\to$ báo chính xác nguyên nhân thay vì xoay vòng mãi. |
| F12 | Người dùng bấm `⌘Q` thoát XFinder khi đang truyền file dở | Mở rộng `applicationShouldTerminate` trong [XFinderApp.swift](file:///Users/wolong/github/XFinder/XFinder/App/XFinderApp.swift#L205) hỏi xác nhận chờ/hủy giống `BrowserWindowController.confirmQuit()`; trong `applicationWillTerminate` luôn gửi `Goodbye(SHUTDOWN)` trước khi đóng socket. |
| F13 | Thiếu quyền `Accessibility` / `Screen Recording` / `Automation` / `iCloud entitlement` | Không hiện công tắc chết; hiển thị nút cấp quyền mở đúng pane System Settings qua `FeatureHub.shared.request(...)`. Khi `CloudSyncController.isAvailable == false` (build tự ký), UI ghi rõ cần Developer ID entitlement. |
| F14 | Người lạ trên Wi-Fi công cộng spam yêu cầu ghép đôi hoặc gửi gói tin khổng lồ | Giới hạn tối đa **4 kết nối người lạ đồng thời**, trần khung **64 KiB** trước khi ghép đôi, chỉ chấp nhận `feature == "pairing"`. Từ chối / timeout chặn địa chỉ & thiết bị đó **60s**, nhân đôi mỗi lần tối đa **10 phút**. |
| F15 | Chuyển máy Mac (Migration Assistant / Time Machine) | So khớp `IOPlatformUUID` lưu cùng cấu hình với máy hiện tại; nếu khác máy hoặc thiếu khóa trong Keychain `ThisDeviceOnly` $\to$ sinh cặp khóa X25519 mới, giữ danh sách thiết bị cũ để ghép lại, không bao giờ để 2 máy Mac chung 1 `device_id`. |

---

## 3. Lộ Trình Triển Khai Chi Tiết Theo 6 Giai Đoạn (Thin Vertical Slices)

Mỗi giai đoạn là **1 nhánh/commit hoàn chỉnh**, biên dịch sạch, đạt `GATE: green` từ `sh scripts/gate-all.sh`, và kiểm thử đo thực tế tách biệt giữa *build / unit test / hành vi sống*.

---

### Giai Đoạn 0 — Vá Nền Tảng Hiện Hữu Của XFinder (1–2 ngày)
**Mục tiêu:** Dọn sạch 2 điểm nghẽn có sẵn trong `QuickShareController` và `ClipboardManager` trước khi nối mạng liên thiết bị.

1. **Vá lỗi OOM trong [QuickShareController.swift](file:///Users/wolong/github/XFinder/XFinder/Core/QuickShareController.swift):**
   - **Hiện trạng lỗi (dòng 204):** `let payload = try? Data(contentsOf: share.url)` đọc toàn bộ tệp vào RAM.
   - **Thay đổi:**
     - Tạo `XFinder/Core/QuickShareStreamingRules.swift` (pure Foundation): parse header `Range: bytes=<start>-<end>`, tính status `200 OK` vs `206 Partial Content`, `Content-Range`, `Accept-Ranges: bytes`, `Content-Length`.
     - Sửa `QuickShareController.receive(on:)` dùng `FileHandle(forReadingFrom:)` đọc từng lát **256 KiB** đẩy tuần tự qua `NWConnection.send(..., completion: .contentProcessed { ... })` (backpressure theo từng chunk, RAM giữ cố định `< 1 MB` kể cả khi chia sẻ file 10 GB!).
     - Hỗ trợ hủy sạch `FileHandle` khi client ngắt kết nối hoặc user bấm `Thu hồi`.
   - **Unit test:** Symlink `QuickShareStreamingRules.swift` vào `Tests/XFinderLogicTests/` + tạo `QuickShareStreamingRulesTests.swift` (test đủ `Range` mở, `Range` đóng, `Range` vượt kích thước `416`, không có `Range` `200`).
2. **Nâng cấp khử Echo-Loop (Text + Ảnh) trong [ClipboardManager.swift](file:///Users/wolong/github/XFinder/XFinder/Core/ClipboardManager.swift):**
   - Tạo `XFinder/Core/Clipboard/ClipboardSyncHashRules.swift` (pure Foundation):
     - `contentHash(kind:payload:) -> Data` (`SHA256(UInt8(kind) || bytes)` — dùng chung cho cả Text, URL, Image).
     - `EchoSuppressionWindow` (TTL 15 giây, khóa tự dọn, kiểm tra `shouldSuppress(hash:now:)`).
     - `OfflineGraceSlot` (lưu đúng 1 bản copy hợp lệ gần nhất không nhạy cảm, hết hạn cứng sau `120` giây).
   - Nối vào `ClipboardManager`: thêm `suppressNextOutboundEcho(hash:)` và callback `onLocalClipReady` (bỏ qua hoàn toàn nếu dính `sensitiveTypeKeywords` hoặc `SecretApps.fragments`).
   - **Unit test:** `ClipboardSyncHashRulesTests.swift` (test trùng Text, trùng Image, hết TTL 15s, hết grace 120s, item `sensitive` không bao giờ lọt vào grace slot).
3. **Cập nhật [Info.plist](file:///Users/wolong/github/XFinder/XFinder/Info.plist):**
   - Thêm `_ferret._tcp` vào `NSBonjourServiceTypes` (giữ nguyên `_xfinder._tcp`).
   - Cập nhật `NSLocalNetworkUsageDescription` giải thích rõ cả theo dõi hệ thống lẫn tìm & kết nối thiết bị trong mạng nội bộ.

**Cổng nghiệm thu GĐ0:**
- `sh scripts/gate-all.sh` $\to$ `GATE: green`.
- Kiểm thử thực tế trên máy Mac: chia sẻ file `> 1 GB` qua `QuickShare`, tải bằng `curl -r 0-1048575` và tải đủ toàn file, theo dõi RAM XFinder không tăng đột biến.

---

### Giai Đoạn 1 — Core Wire Protocol, Mật Mã Noise XX, Khám Phá & Ghép Đôi (4–5 ngày)
**Mục tiêu:** XFinder xuất hiện trong mục `Nearby` của app Ferret Android / `ferret-cli daemon`, ghép đôi thành công bằng cả **mã 6 số SAS** lẫn **QR Code**, duy trì phiên mã hóa `Noise_XX` và hiển thị trạng thái kết nối + pin theo thời gian thực.

#### Danh sách file mới (tất cả đều đăng ký đủ **4 mục** trong `XFinder.xcodeproj/project.pbxproj`!):

**A. Lớp Logic Thuần (Foundation + CryptoKit — symlink toàn bộ vào `Tests/XFinderLogicTests/`):**
1. `XFinder/Core/DeviceHub/Proto/ProtoWireCodec.swift`
   - `ProtoWriter` / `ProtoReader`: hỗ trợ `varint`, `sint32`/`sint64` (zigzag), `fixed32`/`float`, `bytes`/`string`, repeated fields, unknown-field skipping theo đúng spec Proto3.
2. `XFinder/Core/DeviceHub/Proto/FerretCoreMessages.swift`
   - Structs `Sendable, Equatable` bám sát field number trong `proto/ferret/v1/*.proto`:
     `Platform`, `FormFactor`, `DeviceInfo`, `FeatureSupport`, `Announce`, `Envelope`, `WireError`, `ErrorCode`, `PairingOffer`, `PairingRequest`, `PairingChallenge`, `PairingReveal`, `PairingConfirm`, `PairingResponse`, `PairingResult`, `Introduce`, `IntroducedDevice`, `ForgottenDevice`, `Hello`, `VpnReach`, `Ping`, `Pong`, `Presence`, `Goodbye`, `GoodbyeReason`.
3. `XFinder/Core/DeviceHub/Crypto/DeviceIdentityRules.swift`
   - `deriveDeviceID(publicKey32: Data) -> String`: `SHA256(pub)[0..<10]` $\to$ RFC 4648 Base32 lowercase unpadded (16 ký tự).
   - `formatDisplayID(_ wireID: String) -> String`: `xxxx-xxxx-xxxx-xxxx`.
   - `shortDisambiguator(_ wireID: String) -> String`: 4 ký tự cuối in hoa `(J4S3)`.
4. `XFinder/Core/DeviceHub/Crypto/NoiseXXStateMachine.swift`
   - Cài đặt đầy đủ `Noise_XX_25519_ChaChaPoly_SHA256` (`SymmetricState`, `CipherState`, `HandshakeState`) với `prologue = Data("ferret/1".utf8)`, nonce `[0,0,0,0] || UInt64.littleEndian`, giới hạn `n < (1 << 63) - 1`, frame prefix `uint16_be`, và bộ phân mảnh/lắp ghép thông điệp `Envelope` (trần 64 KiB trước pairing / 64 MiB sau pairing).
5. `XFinder/Core/DeviceHub/Crypto/PairingRules.swift`
   - SAS 6 số: `commitment = SHA256(reqNonce)`, kiểm tra `SHA256(revealed) == commitment`, tính `HMAC-SHA256(key: handshakeHash, data: "ferret-compare" || reqNonce || ansNonce)` $\to$ 6 chữ số `000000..999999`.
   - QR Offer: `encodeOfferLink(_:) -> String` (`ferret://pair?o=<unpadded_base64url>`), `decodeOfferLink(_:)`, `computeOfferRequestProof(secret:handshakeHash:)`, `computeOfferResponseProof(secret:handshakeHash:)` (so khớp hằng-thời-gian `constantTimeEqual`).
   - `PairingRateLimiter`: chặn 60s $\to$ 120s $\to$ 240s $\to$ max 600s; giới hạn 4 stranger slot đồng thời.
   - `DeviceListOrderingRules`: nối trước, pin lên đầu, trì hoãn reorder 30s, gom offline khi $\ge 4$, hiện tìm kiếm khi $\ge 9$, phát hiện *đổi máy mới* (trùng tên + cùng OS trong 14 ngày).
6. `XFinder/Core/DeviceHub/Transport/DiscoveryPacketRules.swift`
   - Đóng gói/giải mã UDP `47641`: kiểm tra bắt buộc 4 byte magic `0x46 0x52 0x54 0x01` (`"FRT\x01"`) + `Announce` protobuf.
   - Tạo/đọc mDNS `_ferret._tcp` TXT dictionary (`v`, `id`, `n`, `p`, `f`) và tên instance `<16-char-id>`.
   - `QuietNetworkRules`: băm có muối `(subnet + gatewayMAC)` quyết định chế độ *Announce* vs *Listen-only*.

**B. Lớp Runtime & Kết Nối (AppKit / Network / Security — Swift 6 `actor` & `@MainActor`):**
7. `XFinder/Core/DeviceHub/Crypto/DeviceKeychainStore.swift`
   - Lưu/đọc khóa tĩnh X25519 trong Login Keychain (`svce = "com.xfinder.ferret"`, `acct = "identity.<device_id>"`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), lưu danh sách `PairedDevice` (chứa đủ 32-byte `staticPublicKey`, bảng quyền `allowedFeatures`, `lastHost`, `lastPort`, `vpnAddresses`, `wantsVpnAddresses`) tại `~/Library/Application Support/XFinder/DeviceHub/peers.json` (`chmod 0600`), kiểm tra `IOPlatformUUID` phát hiện Migration.
8. `XFinder/Core/DeviceHub/Transport/DeviceDiscoveryService.swift`
   - Chạy song song `NWListener` quảng bá `_ferret._tcp` + `NWBrowser` tìm `_ferret._tcp` + socket UDP multicast `239.255.70.84:47641` (`SO_REUSEADDR` + `SO_REUSEPORT`).
   - Dò tự động dải cổng `47640`, fallback `47642..47649` khi cổng chính bận.
9. `XFinder/Core/DeviceHub/Transport/DeviceSession.swift` (`actor`)
   - Quản lý 1 kết nối TCP tới 1 peer: Noise XX handshake $\to$ kiểm tra khóa tĩnh 32-byte $\to$ trao đổi `Hello` $\to$ định tuyến `Envelope` theo `(feature, type)` & tương ứng `id`/`reply_to` (`CheckedContinuation` có timeout) $\to$ `Ping`/`Pong` đo RTT (gắn cờ `weakConnection`) $\to$ `Presence` (đọc trạng thái khóa màn hình `com.apple.screenIsLocked` & pin) $\to$ `Introduce` mesh $\to$ `Goodbye`.
   - Reconnect backoff: `1s → 3s → 10s → 30s → 180s`, ưu tiên LAN trước VPN.
10. `XFinder/Core/DeviceHub/Transport/ConnectionDoctor.swift`
    - Chạy 5 bước kiểm tra: Wi-Fi/Ethernet active, kiểm tra route bảng định tuyến (`/sbin/route -n get <ip>` bắt VPN công ty cướp route LAN), phát hiện Client Isolation, kiểm tra cổng cục bộ, tạo chuỗi chẩn đoán ẩn danh **Sao chép chẩn đoán**.
11. `XFinder/Core/DeviceHub/DeviceHubController.swift` (`@MainActor @Observable`)
    - Singleton `DeviceHubController.shared`, reader duy nhất của `UserDefaults.standard.object(forKey: "deviceHub.enabled") as? Bool ?? false`.
    - `applySettings()`, `shutdownForQuit()`, xử lý `NeedsYouItem` (duyệt ghép đôi 6 số, duyệt `Introduce` thêm/xóa thiết bị).

**C. Lớp Giao Diện & Gắn Vào XFinder:**
12. `XFinder/Views/Detail/DeviceHubDetailView.swift`
    - Tuân thủ tuyệt đối `XFinderTokens`, `PageHeader`, `SettingsSection`, `ToggleRow`, `.pageWidthSafe()`, `.fileNameRowSafe()`, toàn bộ chuỗi đi qua `L10n.t(...)`.
    - Gồm: Công tắc tổng `Cho phép Liên kết thiết bị`, banner `Cần bạn duyệt`, danh sách `Thiết bị của bạn` (chọn xem trang chi tiết thiết bị: Overview, What works, Bảng quyền *Thiết bị này được dùng gì*, VPN, Quên thiết bị), danh sách `Gần đây (Nearby)`, Sheet **Thêm thiết bị** (Nearby / Mã QR dùng `CIFilter.qrCodeGenerator` / Dán link `ferret://pair?o=` / Nhập IP:Port), và Sheet **Sửa kết nối (`Connection Doctor`)**.
13. **Cập nhật các file XFinder có sẵn:**
    - `XFinder/Core/FeatureCatalog.swift`: thêm `case deviceHub` (`titleKey: "Liên kết thiết bị"`, `symbol: "laptopcomputer.and.iphone"`, `group: .connect`, `enabledKey: "deviceHub.enabled"`, `defaultOn: false`, `permissions: []`, `idle: .timerWhileActive`).
    - `XFinder/Core/FeatureHub.swift`: thêm `case .deviceHub: DeviceHubController.shared.applySettings()`.
    - `XFinder/Models/SidebarDestination.swift` & `XFinder/Views/RootView.swift`: thêm `case deviceHub` vào nhóm `KẾT NỐI` (icon `"laptopcomputer.and.iphone"`, tile `.indigo`) và route tới `DeviceHubDetailView()`.
    - `XFinder/App/XFinderApp.swift`: gọi `DeviceHubController.shared.applySettings()` trong `applicationDidFinishLaunching`, `shutdownForQuit()` trong `applicationWillTerminate`, và thêm `case "device-pair"` trong `handleFinderURL`.
    - `XFinder/Resources/L10n.strings.json`: nạp toàn bộ chuỗi mới bằng script ADD-ONLY `scripts/add-devicehub-l10n-entries.py`.
    - Cập nhật `FeatureKeyDefaultsTests` & `SidebarDestinationTests`.

**Cổng nghiệm thu GĐ1:**
- Unit tests (chạy trong `< 2s`): `ProtoWireCodecTests`, `DeviceIdentityRulesTests` (khớp vector thực tế `222bd01c... → aleqetvlb6nkhnge`), `NoiseXXStateMachineTests` (khớp vector `cacophony`!), `PairingRulesTests`, `DiscoveryPacketRulesTests` (khớp byte hex thực tế từ `task-89`!).
- `sh scripts/gate-all.sh` $\to$ `GATE: green`.
- **Test sống liên thông (Live Interop Test):** Chạy `ferret-cli daemon` (hoặc cài Ferret APK trên điện thoại Android) cùng Wi-Fi $\to$ XFinder thấy trong `Nearby`, bấm Ghép đôi 6 số + quét QR thành công, hiện tên máy & % pin chính xác.

---

### Giai Đoạn 2 — Đồng Bộ Clipboard, Drop File/Thư Mục (Resume + SHA-256), Khay Thả Notch & Finder Menu (4–5 ngày)
**Mục tiêu:** Hai tính năng dùng nhiều nhất hàng ngày (Copy-Paste 2 chiều + Truyền file/thư mục chống rớt mạng) chạy trơn tru và hòa làm một với Notch & Finder của XFinder.

1. **Clipboard 2 Chiều (`ferret.clipboard.v1`):**
   - `XFinder/Core/DeviceHub/Proto/FerretClipboardDropMessages.swift` (`ClipKind`, `ClipItem`, `ClipPush`, `FileInfo`, `TransferOffer`, `TransferAnswer`, `DeclineReason`, `Chunk`, `ChunkReceived`, `FileComplete`, `FileVerified`, `TransferComplete`, `Cancel`, `FailureReason`, `ResumeRequest`, `UploadTicketRequest`, `UploadSlot`, `UploadTicket`, `UploadTicketCancel`).
   - `XFinder/Core/DeviceHub/Features/HubClipboardBridge.swift`:
     - Nối vào `ClipboardManager.shared`: gửi `ClipPush` cho Text/URL/Image ($\le 10$ MB) tới các peer có bật quyền `clipboard`.
     - Nhận `ClipPush`: đẩy hash vào `suppressNextOutboundEcho` $\to$ ghi `NSPasteboard.general` (nếu bật tự nhận) $\to$ gắn nhãn nguồn tên thiết bị trong lịch sử `ClipboardManager` (nếu không `sensitive`).
     - Hỗ trợ gửi bù bản copy trong **Offline Grace Window 2 phút** khi thiết bị vừa nối lại.
     - Công tắc riêng: `deviceHub.clipboard.autoSend`, `deviceHub.clipboard.autoReceive`, `deviceHub.clipboard.syncImages`, `deviceHub.clipboard.includePasswords` (mặc định `false`).
2. **Drop File & Thư Mục (`ferret.drop.v1`):**
   - `XFinder/Core/DeviceHub/Features/HubDropRules.swift` (pure Foundation + Unit Tests):
     - Kiểm tra dung lượng trống trước khi nhận (`freeBytes` vs tổng `FileInfo.size`).
     - `sanitizeRelativePath(folder:name:)`: lọc `..`, `\`, tên cấm Windows, ký tự Bidi override (`U+202A..U+202E`, `U+2066..U+2069`).
     - `nonOverwritingURL(in:name:isDirectory:)`: sinh `photo (1).jpg`, `Photos (2)` không bao giờ ghi đè hay merge thư mục cũ.
     - State machine cửa sổ chunk (`chunkSize = 256 KiB`, `ackEvery = 8` chunks = 2 MiB in-flight) & tính tốc độ/ETA.
   - `XFinder/Core/DeviceHub/Features/HubDropService.swift`:
     - Streaming ghi ra file ẩn `.xfinder-part-<transfer_id>-<idx>`, băm `CryptoKit.SHA256` tăng dần song song khi ghi đĩa.
     - Khi nhận `FileComplete`: kiểm tra SHA-256 $\to$ đặt lại `modificationDate` (`modified_ms`) $\to$ `FileManager.moveItem` nguyên tử.
     - Rớt mạng giữa chừng: giữ `.part` + metadata resume, tự gửi `ResumeRequest` khi thiết bị quay lại.
     - Chặn thoát app giữa lúc đang truyền file (`applicationShouldTerminate`).
3. **Tích hợp UI vào Notch, LiveActivity & FinderSync:**
   - Thêm dải chip thiết bị đang kết nối ở đáy **Khay thả Notch (`DropTray`)**: kéo file từ Finder/Notch thả thẳng vào tên điện thoại để bắn đi ngay; hoặc chọn nhiều file trong `DropTraySelection` bấm *"Gửi tới <Tên máy>"*.
   - Thêm `case deviceHub` vào `LiveActivity.Kind` trong [LiveActivity.swift](file:///Users/wolong/github/XFinder/XFinder/Core/Notch/LiveActivity.swift): hiện thanh tiến độ gửi/nhận file (`level: 0...1`) và thông báo nhận xong có nút **Mở** / **Hiện trong Finder**.
   - Cập nhật [FinderSync.swift](file:///Users/wolong/github/XFinder/XFinder/FinderSyncExtension/FinderSync.swift) thêm `"Gửi tới thiết bị qua XFinder"` (`xfinder://device-send?path=...`) và xử lý `case "device-send"` trong `XFinderApp.swift` (nếu 1 máy đang nối: gửi thẳng kèm 3 giây **Hoàn tác** trên Notch; nếu nhiều máy: bật popover chọn máy).

**Cổng nghiệm thu GĐ2:**
- `sh scripts/gate-all.sh` $\to$ `GATE: green`.
- Test sống: Copy chữ + ảnh PNG 5 MB qua lại Mac ↔ Android (0 echo-loop, 1Password không bay qua); kéo thư mục 200 file + 1 video 1.5 GB từ Notch XFinder sang Android, tắt Wi-Fi giữa chừng rồi bật lại $\to$ tự nối tiếp đúng byte, SHA-256 khớp 100%, không ghi đè file cũ.

---

### Giai Đoạn 3 — Cầu Nối Khử Ma Sát Cho iOS: `UploadTicket` + `LocalSend v2` + Nâng Cấp `CloudKit` (4–5 ngày)
**Mục tiêu:** Giải quyết bài toán iOS mà bạn vừa nêu: iPhone gửi video nhiều GB không đứt khi khóa máy, nhận file từ bạn bè dùng LocalSend không cần ghép đôi, và đồng bộ lịch sử Clipboard Mac ↔ iPhone không dính trần 1 MB.

1. **LocalSend v2 & iOS Background `UploadTicket` (`XFinder/Core/DeviceHub/Interop/`):**
   - `LocalSendInteropRules.swift` (pure Foundation + Unit Tests): parse JSON `/api/localsend/v2/{register,prepare-upload,upload,cancel}`, kiểm tra private LAN CIDR (chặn mọi IP công cộng), quản lý cửa sổ nhận khách 10 phút (`Allow once` / `Allow 10 min`).
   - `LocalSendInteropService.swift`:
     - Sinh chứng chỉ TLS tự ký P-256/RSA cục bộ trong `DeviceHub/localsend-cert`, tính `SHA-256(DER)` làm LocalSend fingerprint.
     - Lắng nghe multicast `224.0.0.167:53317` + HTTPS `53317` (fallback cổng trống nếu app LocalSend gốc đang chạy).
     - Nối thẳng với `UploadTicketRequest` của `HubDropService`: khi iPhone đã ghép đôi xin `UploadTicket`, cấp `session_id` + `file_id` + `token` + `certificate_sha256` ràng buộc đúng IP phiên Noise để `nsurlsessiond` trên iPhone đẩy file nền hoàn chỉnh!
     - Mọi offer từ máy LocalSend lạ đều dừng ở mục **Cần bạn duyệt** (`LiveActivity` + `DeviceHubDetailView`) bắt buộc bấm **Chấp nhận / Từ chối**.
2. **Nâng cấp [CloudSyncController.swift](file:///Users/wolong/github/XFinder/XFinder/Core/CloudSyncController.swift) cho Mac ↔ iPhone:**
   - Giữ chế độ kiểm tra trung thực `CKContainer.accountStatus()` / entitlement (nếu bản build tự ký chưa có iCloud entitlement thì báo rõ trạng thái, không treo hay crash).
   - Khi có entitlement trả phí: dùng `CKDatabase` Private (record type `XFClipboardItem`: `id`, `kind`, `text`, `imageAsset: CKAsset`, `sourceDevice`, `contentHash`, `createdAt`) + `CKQuerySubscription` gửi Silent Push sang iPhone $\to$ vượt hoàn toàn giới hạn 1 MB, đồng bộ cả ảnh & lịch sử 100 mục ngay cả khi khác Wi-Fi.
   - Lọc tuyệt đối `sensitive == true` không bao giờ đẩy lên CloudKit.
3. **Bản thiết kế gọn cho iOS Companion App (tùy chọn làm ở bước sau nếu muốn thay hẳn Ferret iOS):**
   - **App Group chung** (`group.com.xfinder.ios`) chứa SQLite lịch sử clip nhận từ CloudKit + LAN.
   - **Target 1 — `XFinderKeyboard` (Custom Keyboard Extension):** Hiện danh sách 20 clip gần nhất từ Mac ngay trên thanh bàn phím iOS $\to$ 1 chạm dán vào Zalo/Telegram/Safari mà không cần rời app và không bị popup `"Allow Paste?"`.
   - **Target 2 — `XFinderShare` (Share Extension):** APFS clone file vào App Group container + khởi chạy `URLSessionConfiguration.background(withIdentifier:)` (`sharedContainerIdentifier`) đẩy thẳng vào `UploadTicket` của XFinder Mac $\to$ không cần mở app chính.
   - **Target 3 — `AppIntents` (`SendClipboardIntent`, `SendLastPhotoIntent`):** Gắn vào Action Button / Control Center / Back Tap 2 lần để bắn clipboard về IP LAN của Mac trong `< 200ms` (rớt LAN fallback CloudKit).

**Cổng nghiệm thu GĐ3:**
- `sh scripts/gate-all.sh` $\to$ `GATE: green`.
- Test sống: Mở LocalSend trên iPhone/Android gửi 3 ảnh vào XFinder $\to$ hiện thẻ duyệt trên Notch $\to$ lưu an toàn; test Ferret iOS gửi video 500 MB qua `UploadTicket` rồi bấm nút khóa màn hình iPhone $\to$ file vẫn tải đủ 100% về Mac.

---

### Giai Đoạn 4 — Liên Tục Điện Thoại: Thông Báo, SMS/MMS, Cuộc Gọi, Ảnh, Camera (`⌃⌘P`), Handoff & Media (6–8 ngày)
**Mục tiêu:** Hoàn thiện trọn bộ trải nghiệm "điện thoại nằm trong túi, mọi việc làm trên Mac" ngay trong XFinder.

1. **Thông báo (`ferret.notifications.v1`) — `HubNotificationsRules.swift` + `HubNotificationsService.swift`:**
   - Bộ giới hạn tốc độ thuần: tối đa **3 popup/phút/app**, **6 popup/phút/điện thoại**; còn lại xếp im lặng + 1 dòng tóm tắt.
   - Xử lý `CatchUp` khi kết nối lại (1 dòng tóm tắt, xóa các thông báo không còn trong `active_keys`), ẩn nội dung khi `text_hidden == true` (*"Mã xác thực đã ẩn"*) hoặc khi màn hình Mac khóa (`Presence.away`), đồng bộ `Reply` (`InvokeAction`) & `Dismiss` 2 chiều, quản lý danh sách app (`AppFilter`: All / AllExcept / Only).
2. **Tin nhắn SMS/MMS (`ferret.messages.v1`) — `HubMessagesRules.swift` + `HubMessagesStore.swift`:**
   - Lưu đệm cục bộ trong `Application Support/XFinder/DeviceHub/messages/` (xóa sạch khi `Forget` thiết bị).
   - Tìm kiếm bỏ dấu tiếng Việt (`.diacriticInsensitive`), tự tách mã OTP (`Copy code`), phân trang `before_date_ms + skip_ids`, khử trùng lặp thông báo với `HubNotificationsService`.
3. **Cuộc gọi (`ferret.calls.v1`) — `HubCallsService.swift`:**
   - Đẩy cuộc gọi đang reo lên **Notch `LiveActivity`** với 3 nút: **Trả lời**, **Từ chối**, **Tắt chuông** + bộ đếm thời gian bù lệch đồng hồ (`sent_at_ms`).
   - Nối trực tiếp vào `NowPlayingMonitor.shared`: tự tạm dừng nhạc khi có cuộc gọi và chỉ phát lại nếu chính XFinder đã dừng nó.
   - Bàn phím quay số + 50 cuộc gọi gần nhất trong tab `Cuộc gọi` của `DeviceHubDetailView`.
4. **Duyệt Ảnh & Camera (`ferret.photos.v1` + `ferret.camera.v1`) — `HubPhotosAndCamera.swift`:**
   - Tải thumbnail theo vùng cuộn (cache LRU tối đa **64 MB** trong `Caches/XFinder/DeviceHub/photos/`, tự dọn khi `MemoryPressureRelief` bắn cảnh báo bộ nhớ!).
   - **`NSFilePromiseProvider` kéo ảnh từ lưới ra Slack/Mail/Finder:** Bắt đầu kéo ngay lập tức; chỉ gọi `PhotoFetchRequest` tải ảnh gốc khi người dùng thả vào app đích.
   - Công tắc **Tự nhận ảnh chụp màn hình mới** (`ScreenshotSubscription`).
   - Phím tắt **`⌃⌘P` (Chụp ảnh bằng điện thoại)** gửi `CaptureRequest` (hỗ trợ cả `CAPTURE_KIND_DOCUMENT` cho iPhone) $\to$ ảnh về tự nạp vào `ClipboardManager` + thư mục nhận.
5. **Handoff, Browser Bridge & Media (`ferret.handoff.v1` + `ferret.media.v1`) — `HubHandoffAndMedia.swift`:**
   - Bộ lọc URI an toàn trong `HubHandoffRules.swift`: chỉ mở `https`, `http`, `mailto`, `tel`, `geo`, app deep-link; **từ chối tuyệt đối** `file://`, `content://`, `javascript:`, `data:`, `intent:`.
   - WebSocket server cục bộ `127.0.0.1:47650..47654` kiểm tra nghiêm `Host` + `Origin` (`chrome-extension://` / `moz-extension://`) trước HTTP upgrade, ghép đôi 6 số + lưu `SHA256(token)`, hỗ trợ đồng bộ giây video `videoTime` & `scrollY`.
   - Nối `NowPlayingMonitor.shared` của XFinder phát/nhận `MediaState` (nội suy vị trí không dùng timer mạng) và nút **Nghe tiếp tại đây (`Continue here`)** có fallback tự phát lại bên nguồn nếu mở lỗi.

**Cổng nghiệm thu GĐ4:**
- `sh scripts/gate-all.sh` $\to$ `GATE: green`.
- Test sống với Android: nhận thông báo chat & bấm Reply từ Mac, kiểm tra chống bão khi gửi 10 tin liên tục; gọi vào điện thoại $\to$ Notch hiện thẻ cuộc gọi & nhạc trên Mac tự dừng; kéo 1 ảnh từ tab `Ảnh` thả thẳng vào Finder; bấm `⌃⌘P` chụp ảnh trên điện thoại rồi `⌘V` dán ngay vào Notes.

---

### Giai Đoạn 5 — Điều Khiển, Nguồn, Quick Share Receiver & Phản Chiếu Màn Hình 60fps (6–8 ngày)
**Mục tiêu:** Đưa các tính năng nâng cao (Remote Input, Find/WoL/Actions, Tự khóa khi rời đi, Quick Share không cần app, và Phản chiếu màn hình điện thoại 60fps) vào XFinder.

1. **Điều khiển, Chuông, WoL, Lệnh máy tính & Tự khóa (`ferret.remote_input.v1`, `find`, `wake`, `actions`):**
   - `HubControlAndPower.swift`:
     - **Nhận điều khiển từ điện thoại (`CGEvent`):** Kiểm tra quyền `Accessibility` (`AXIsProcessTrusted()`), hiện băng rôn cố định trên Notch *"Pixel 7 đang điều khiển máy Mac · Dừng"*, tự ngắt sau 10 phút rảnh và nhả sạch mọi phím đang giữ khi `ControlStop`.
     - **Tìm máy (`Ring`):** Lưu mức âm lượng & trạng thái mute cũ, mở tiếng phát chuông, nảy Dock, hiện thẻ **Đã tìm thấy**, khôi phục âm lượng cũ khi dừng.
     - **Wake-on-LAN:** Chia sẻ card mạng vật lý (`WakeInfo`), bắn 102-byte Magic Packet tới broadcast & IP cuối (cổng `9` & `7`), làm trạm relay bắn hộ khi iPhone gọi `WakeRequest`.
     - **Lệnh máy tính (`Actions`):** `lock` (tối đa 1 lần/10s), `sleep` (`pmset sleepnow`), `restart`/`shut_down` (AppleEvents `System Events` + đếm ngược 10 giây có nút Hủy), lệnh cá nhân chạy `Process` **không qua shell** (timeout 30s, chỉ gửi `id` + `title`).
     - **Tự khóa khi điện thoại Android rời đi:** Chỉ kích hoạt khi rớt kết nối không có `Goodbye` đủ `1..10` phút + `CGEventSource.secondsSinceLastEventType >= 60s` + đếm ngược 10s không ai bấm Hủy.
     - **Chia sẻ phím chuột KVM (`⌃⌥→` / `⌃⌥⎋`):** Cặp `addGlobalMonitorForEvents` + `addLocalMonitorForEvents` (Rule #6!), tự đổi `⌘C/V/X/A/Z` $\to$ `Ctrl+...` cho Windows/Linux, kiểm tra `IsSecureEventInputEnabled()` để không bao giờ nuốt ô nhập mật khẩu.
2. **Nhận từ Android Quick Share (`QuickShareReceiver.swift`):**
   - Chỉ bật trong cửa sổ **10 phút** (`Show 10 min`). Quảng bá `_FC9F5ED42C8A._tcp`, bắt tay **UKEY2 P-256** (`CryptoKit.P256`), hiện PIN 4 số lên Notch để đối chiếu, giải mã AES-256 và lưu vào thư mục nhận.
   - Bổ sung `_FC9F5ED42C8A._tcp` vào `Info.plist` (`NSBonjourServiceTypes`).
3. **Phản chiếu màn hình điện thoại & Webcam Wi-Fi (`PhoneMirrorWindow.swift` + `HubMirrorController.swift`):**
   - `NSWindow` riêng khóa tỷ lệ khung hình (`contentAspectRatio`), thanh toolbar mảnh ở đỉnh tự mờ khi chuột đứng yên nhưng giữ nguyên chiều cao (không giật hình), phím tắt `⌘0`, `⌘+`, `⌘-`, `⇧⌘S` (lưu ảnh PNG nguyên độ phân giải).
   - Giải mã phần cứng H.264 Annex-B 60fps bằng `VTDecompressionSession` (`CMVideoFormatDescriptionCreateFromH264ParameterSets` từ `StreamConfig.sps`/`pps`), phát âm thanh 48kHz Opus/PCM bằng `AVAudioEngine` đồng bộ `pts_us`, gửi `Stats` mỗi 1 giây và `KeyframeRequest` khi mất gói.
   - Tùy chọn cáp USB: tích hợp `scrcpy-server` (Apache-2.0) + `adb` (tải theo yêu cầu có kiểm tra SHA-256) hỗ trợ tắt màn hình vật lý điện thoại.

---

## 4. Checklist Quy Trình Bắt Buộc Khi Thực Thi Mỗi Giai Đoạn Trong Repo XFinder

Để mọi PR/commit trong XFinder không bao giờ gãy build ngầm hoặc bị từ chối bởi các cổng tự động:

1. **Tạo nhánh tách biệt:**
   ```sh
   /bin/sh -c 'cd /Users/wolong/github/XFinder && git switch -c agent/antigravity-device-hub'
   ```
2. **Mỗi file `.swift` mới $\to$ đủ 4 mục trong `XFinder.xcodeproj/project.pbxproj`:**
   - `PBXBuildFile` + `PBXFileReference` + thành viên trong `PBXGroup` + dòng trong `PBXSourcesBuildPhase`.
   - Kiểm tra ngay bằng:
     ```sh
     plutil -lint /Users/wolong/github/XFinder/XFinder.xcodeproj/project.pbxproj
     ```
   - Sau khi build, bắt buộc `grep "Compiling <TenFile>.swift"` trong log build để xác nhận file thực sự được Xcode biên dịch.
3. **Mỗi file `*Rules.swift` mới $\to$ tạo symlink trong `Tests/XFinderLogicTests/`:**
   - Chạy `swift test --package-path /Users/wolong/github/XFinder/Tests` và cố ý tiêm 1 lỗi nhỏ vào logic để chắc chắn unit test báo **RED** trước khi giữ **GREEN**.
4. **Mỗi chuỗi hiển thị tiếng Việt mới $\to$ dùng `L10n.t("...")` và nạp bằng script ADD-ONLY:**
   - Không đặt `\(value)` bên trong `L10n.t(...)`; tách ghép mảnh với `scope: "fragment"` giữ khoảng trắng mép.
5. **Mỗi công tắc Settings mới $\to$ thêm dòng vào `FeatureKeyDefaultsTests`** (đảm bảo default trong `FeatureCatalog.swift`, engine reader và `@AppStorage` khớp tuyệt đối).
6. **Chạy cổng tổng trước khi chốt từng giai đoạn:**
   ```sh
   /bin/sh -c 'cd /Users/wolong/github/XFinder && sh scripts/gate-all.sh'
   ```
   - Yêu cầu kết thúc bằng `GATE: green` (bao gồm build arm64, toàn bộ unit tests, 6 cổng L10n đều `TOTAL 0`, `audit-ui-tokens.py` `TOTAL 0`).
   - Không dùng `XFinder.app/Contents/MacOS/XFinder` để chạy thử từ terminal — luôn dùng `open -a XFinder` hoặc `open "xfinder://settings?page=deviceHub"`.
7. **Nghiệm thu thực tế tách biệt 3 mục trong worklog (`docs/AGENT_WORKLOG.md`):**
   - (a) Kết quả build & `gate-all.sh` verbatim,
   - (b) Kết quả unit tests + vector mật mã/wire,
   - (c) Kết quả test sống trên app đã cài (ghi rõ đo từ app cài đặt hay từ terminal, và phần nào chưa test trên thiết bị thật).
