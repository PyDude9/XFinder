import Foundation
import CryptoKit

/// Pure rules, models, and Proto3 message codecs for `DeviceHub` (Ferret v1 clean-room compatible).
///
/// Symlinked into `Tests/XFinderLogicTests/` so `swift test` verifies every state transition,
/// wire field tag, clipboard echo guard, path sanitizer, and reconnect schedule alongside `cargo test`.
enum DeviceHubRules {
    static let enabledKey = "deviceHub.enabled"
    static let localSendEnabledKey = "deviceHub.localSendEnabled"
    static let defaultOn = false
    static let defaultTCPPort: UInt16 = 47640
    static let localSendPort: UInt16 = 53317
    static let fallbackTCPPorts: [UInt16] = [47642, 47643, 47644, 47645, 47646, 47647, 47648, 47649]
    static let udpAnnouncePort: UInt16 = 47641
    static let multicastAddress = "239.255.70.84"
    static let bonjourServiceType = "_ferret._tcp"

    // MARK: - Device Identity & Formatting

    private static let base32Alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)

    static func deriveDeviceID(fromPublicKey pubKey32: Data) -> String {
        guard pubKey32.count == 32 else { return "" }
        let digest = Array(SHA256.hash(data: pubKey32))
        var out: [UInt8] = []
        out.reserveCapacity(16)
        // 10 bytes = 80 bits = 16 * 5-bit Base32 chars
        var acc: UInt64 = 0
        var bits = 0
        for i in 0..<10 {
            acc = (acc << 8) | UInt64(digest[i])
            bits += 8
            while bits >= 5 {
                bits -= 5
                let idx = Int((acc >> bits) & 0x1F)
                out.append(base32Alphabet[idx])
            }
        }
        return String(bytes: out, encoding: .utf8) ?? ""
    }

    static func groupedDeviceID(_ id: String) -> String {
        guard id.count == 16 else { return id }
        let chars = Array(id)
        return String(chars[0..<4]) + "-" + String(chars[4..<8]) + "-"
            + String(chars[8..<12]) + "-" + String(chars[12..<16])
    }

    static func shortSuffix(_ id: String) -> String {
        guard id.count >= 4 else { return id.uppercased() }
        return String(id.suffix(4)).uppercased()
    }

    static func sfSymbol(platform: Int, formFactor: Int) -> String {
        switch (platform, formFactor) {
        case (2, 1): return "iphone"
        case (2, 2): return "ipad"
        case (_, 1): return "iphone"
        case (_, 2): return "ipad"
        case (_, 3): return "laptopcomputer"
        case (_, 4): return "desktopcomputer"
        case (_, 5): return "server.rack"
        default: return "laptopcomputer.and.iphone"
        }
    }

    // MARK: - Per-Device Feature ACL & Reconnect Schedule

    struct FeatureACL: Codable, Equatable, Sendable {
        var clipboardSend: Bool = true
        var clipboardReceive: Bool = true
        var dropSend: Bool = true
        var dropReceive: Bool = true
        var dropAutoAccept: Bool = true
        var handoff: Bool = true
        var media: Bool = true
        var notifications: Bool = true
        var calls: Bool = true
        var findRing: Bool = true
        var wakeRelay: Bool = true
        var computerActions: Bool = false
        var proximityAutoLock: Bool = false
        var allowVPN: Bool = false

        func advertisedFeatures() -> [FerretProto.FeatureSupport] {
            var out: [FerretProto.FeatureSupport] = [
                .init(id: "session", version: 1, flags: []),
                .init(id: "pairing", version: 1, flags: []),
            ]
            var clipFlags: [String] = []
            if clipboardSend { clipFlags.append("send") }
            if clipboardReceive { clipFlags.append("receive") }
            if !clipFlags.isEmpty {
                out.append(.init(id: "clipboard", version: 1, flags: clipFlags))
            }
            var dropFlags: [String] = []
            if dropSend { dropFlags.append("send") }
            if dropReceive {
                dropFlags.append("receive")
                dropFlags.append("folders")
            }
            if !dropFlags.isEmpty {
                out.append(.init(id: "drop", version: 1, flags: dropFlags))
            }
            if handoff {
                out.append(.init(id: "handoff", version: 1, flags: ["send", "receive"]))
            }
            if media {
                out.append(.init(id: "media", version: 1, flags: ["share", "control"]))
            }
            if notifications {
                out.append(.init(id: "notifications", version: 1, flags: ["receive"]))
            }
            if calls {
                out.append(.init(id: "calls", version: 1, flags: ["viewer"]))
            }
            if findRing {
                out.append(.init(id: "find", version: 1, flags: ["ring", "caller"]))
            }
            if wakeRelay {
                out.append(.init(id: "wake", version: 1, flags: ["target", "relay"]))
            }
            if computerActions {
                out.append(.init(id: "actions", version: 1, flags: ["host", "caller"]))
                out.append(.init(id: "remote_input", version: 1, flags: ["lock"]))
            }
            return out
        }

        func allowsInbound(feature: String) -> Bool {
            switch feature {
            case "session", "pairing": return true
            case "clipboard": return clipboardReceive
            case "drop": return dropReceive || dropSend
            case "handoff": return handoff
            case "media": return media
            case "notifications": return notifications
            case "calls": return calls
            case "find": return findRing
            case "wake": return wakeRelay
            case "actions", "remote_input": return computerActions
            default: return false
            }
        }
    }

    static let reconnectDelaysSeconds: [TimeInterval] = [1, 3, 10, 30, 120]

    static func reconnectDelay(attempt: Int) -> TimeInterval {
        let clamped = max(0, min(attempt, reconnectDelaysSeconds.count - 1))
        return reconnectDelaysSeconds[clamped]
    }

    /// Rounds battery percent cleanly per Ferret Presence spec: 5% steps when >= 20%, 1% steps below 20%.
    static func roundedPresenceBattery(_ rawPercent: Int?) -> Int32 {
        guard let p = rawPercent else { return -1 }
        let clamped = max(0, min(100, p))
        if clamped < 20 { return Int32(clamped) }
        return Int32((clamped / 5) * 5)
    }

    // MARK: - Clipboard Echo Guard & 2-Minute Offline Grace Slot

    enum ClipKind: UInt32, Equatable, Sendable {
        case unspecified = 0
        case text = 1
        case image = 2
        case url = 3
    }

    struct OutboundClip: Equatable, Sendable {
        var kind: ClipKind
        var text: String
        var imageBytes: Data
        var imageMime: String
        var contentHash: Data
        var createdAtMs: Int64
    }

    struct InboundClip: Equatable, Sendable {
        var id: String
        var kind: ClipKind
        var text: String
        var imageBytes: Data
        var imageMime: String
        var sourceDeviceID: String
        var sourceDeviceName: String
        var sensitive: Bool
        var contentHash: Data
    }

    static let maxTextClipBytes = 1_048_576      // 1 MiB
    static let maxImageClipBytes = 10_485_760    // 10 MiB
    static let echoSuppressionWindow: TimeInterval = 15.0
    static let offlineGraceWindow: TimeInterval = 120.0

    static func clipContentHash(kind: ClipKind, payload: Data) -> Data {
        var h = SHA256()
        h.update(data: Data([UInt8(kind.rawValue & 0xFF)]))
        h.update(data: payload)
        return Data(h.finalize())
    }

    struct ClipboardSyncGate: Equatable, Sendable {
        private struct HashStamp: Equatable, Sendable {
            var hash: Data
            var at: Date
        }
        private struct GraceStamp: Equatable, Sendable {
            var clip: OutboundClip
            var at: Date
        }
        private var inboundHashes: [HashStamp] = []
        private var graceClip: GraceStamp?

        mutating func recordInbound(hash: Data, now: Date) {
            inboundHashes.removeAll { now.timeIntervalSince($0.at) > echoSuppressionWindow }
            inboundHashes.append(HashStamp(hash: hash, at: now))
        }

        mutating func shouldSuppressOutbound(hash: Data, now: Date) -> Bool {
            inboundHashes.removeAll { now.timeIntervalSince($0.at) > echoSuppressionWindow }
            return inboundHashes.contains { $0.hash == hash }
        }

        mutating func storeOfflineGrace(_ clip: OutboundClip, now: Date) {
            graceClip = GraceStamp(clip: clip, at: now)
        }

        mutating func popValidOfflineGrace(now: Date) -> OutboundClip? {
            guard let entry = graceClip else { return nil }
            graceClip = nil
            return now.timeIntervalSince(entry.at) <= offlineGraceWindow ? entry.clip : nil
        }
    }

    // MARK: - Non-Overwriting File Naming

    static func uniqueFileName(_ originalName: String, exists: (String) -> Bool) -> String {
        if !exists(originalName) { return originalName }
        let lower = originalName.lowercased()
        let stem: String
        let ext: String
        if let compound = [".tar.gz", ".tar.xz", ".tar.bz2", ".tar.zst"].first(where: { lower.hasSuffix($0) && originalName.count > $0.count }) {
            let cut = originalName.index(originalName.endIndex, offsetBy: -compound.count)
            stem = String(originalName[..<cut])
            ext = String(originalName[originalName.index(after: cut)...])
        } else if let dot = originalName.lastIndex(of: "."), dot > originalName.startIndex, originalName.index(after: dot) < originalName.endIndex {
            stem = String(originalName[..<dot])
            ext = String(originalName[originalName.index(after: dot)...])
        } else {
            stem = originalName
            ext = ""
        }
        for i in 1...9999 {
            let candidate = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            if !exists(candidate) { return candidate }
        }
        return "\(originalName)-\(UUID().uuidString.prefix(6))"
    }
}

// MARK: - Zero-Dependency Swift Proto3 Wire Codec (Exact MIT Field Tags)

enum FerretProto {
    struct Writer {
        private(set) var data = Data()

        mutating func writeVarint(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                data.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            data.append(UInt8(v))
        }

        mutating func writeTag(_ field: UInt32, wire: UInt8) {
            writeVarint((UInt64(field) << 3) | UInt64(wire))
        }

        mutating func writeUInt64(_ field: UInt32, _ v: UInt64) {
            guard v != 0 else { return }
            writeTag(field, wire: 0)
            writeVarint(v)
        }

        mutating func writeUInt32(_ field: UInt32, _ v: UInt32) {
            guard v != 0 else { return }
            writeTag(field, wire: 0)
            writeVarint(UInt64(v))
        }

        mutating func writeInt64(_ field: UInt32, _ v: Int64) {
            guard v != 0 else { return }
            writeTag(field, wire: 0)
            writeVarint(UInt64(bitPattern: v))
        }

        mutating func writeInt32(_ field: UInt32, _ v: Int32) {
            guard v != 0 else { return }
            writeTag(field, wire: 0)
            writeVarint(UInt64(bitPattern: Int64(v)))
        }

        mutating func writeBool(_ field: UInt32, _ v: Bool) {
            guard v else { return }
            writeTag(field, wire: 0)
            data.append(1)
        }

        mutating func writeBytes(_ field: UInt32, _ bytes: Data) {
            guard !bytes.isEmpty else { return }
            writeTag(field, wire: 2)
            writeVarint(UInt64(bytes.count))
            data.append(bytes)
        }

        mutating func writeMessage(_ field: UInt32, _ msgBytes: Data) {
            writeTag(field, wire: 2)
            writeVarint(UInt64(msgBytes.count))
            data.append(msgBytes)
        }

        mutating func writeString(_ field: UInt32, _ s: String) {
            writeBytes(field, Data(s.utf8))
        }

        mutating func writeRepeatedString(_ field: UInt32, _ list: [String]) {
            for s in list {
                let b = Data(s.utf8)
                writeTag(field, wire: 2)
                writeVarint(UInt64(b.count))
                data.append(b)
            }
        }
    }

    struct Reader {
        let bytes: [UInt8]
        var pos: Int = 0

        init(_ data: Data) { self.bytes = Array(data) }

        var isAtEnd: Bool { pos >= bytes.count }

        mutating func readVarint() -> UInt64? {
            var res: UInt64 = 0
            var shift: UInt64 = 0
            while shift < 64 {
                guard pos < bytes.count else { return nil }
                let b = bytes[pos]
                pos += 1
                res |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return res }
                shift += 7
            }
            return nil
        }

        mutating func readTag() -> (field: UInt32, wire: UInt8)? {
            guard !isAtEnd, let raw = readVarint() else { return nil }
            let f = UInt32(raw >> 3)
            guard f != 0 else { return nil }
            return (f, UInt8(raw & 0x07))
        }

        mutating func readData() -> Data? {
            guard let lenU64 = readVarint(), lenU64 <= UInt64(bytes.count - pos) else { return nil }
            let len = Int(lenU64)
            let out = Data(bytes[pos..<(pos + len)])
            pos += len
            return out
        }

        mutating func readString() -> String? {
            guard let d = readData() else { return nil }
            return String(data: d, encoding: .utf8)
        }

        mutating func skip(wire: UInt8) -> Bool {
            switch wire {
            case 0: return readVarint() != nil
            case 1:
                guard pos + 8 <= bytes.count else { return false }
                pos += 8
                return true
            case 2: return readData() != nil
            case 5:
                guard pos + 4 <= bytes.count else { return false }
                pos += 4
                return true
            default: return false
            }
        }
    }

    struct DeviceInfo: Codable, Equatable, Sendable {
        var id: String = ""
        var name: String = ""
        var platform: UInt32 = 3 // MACOS
        var formFactor: UInt32 = 3 // LAPTOP
        var model: String = ""
        var appVersion: String = "1.4.0"
        var protocolVersion: UInt32 = 1
        var oldestProtocolVersion: UInt32 = 1

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, id)
            w.writeString(2, name)
            w.writeUInt32(3, platform)
            w.writeUInt32(4, formFactor)
            w.writeString(5, model)
            w.writeString(6, appVersion)
            w.writeUInt32(7, protocolVersion)
            w.writeUInt32(8, oldestProtocolVersion)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.id = s
                case (2, 2): guard let s = r.readString() else { return nil }; m.name = s
                case (3, 0): guard let v = r.readVarint() else { return nil }; m.platform = UInt32(truncatingIfNeeded: v)
                case (4, 0): guard let v = r.readVarint() else { return nil }; m.formFactor = UInt32(truncatingIfNeeded: v)
                case (5, 2): guard let s = r.readString() else { return nil }; m.model = s
                case (6, 2): guard let s = r.readString() else { return nil }; m.appVersion = s
                case (7, 0): guard let v = r.readVarint() else { return nil }; m.protocolVersion = UInt32(truncatingIfNeeded: v)
                case (8, 0): guard let v = r.readVarint() else { return nil }; m.oldestProtocolVersion = UInt32(truncatingIfNeeded: v)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct FeatureSupport: Codable, Equatable, Sendable {
        var id: String = ""
        var version: UInt32 = 1
        var flags: [String] = []

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, id)
            w.writeUInt32(2, version)
            w.writeRepeatedString(3, flags)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.id = s
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.version = UInt32(truncatingIfNeeded: v)
                case (3, 2): guard let s = r.readString() else { return nil }; m.flags.append(s)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct Envelope: Equatable, Sendable {
        var id: UInt64 = 0
        var replyTo: UInt64 = 0
        var feature: String = ""
        var type: String = ""
        var payload = Data()
        var errorCode: UInt32 = 0
        var errorMessage: String = ""
        var expectsReply: Bool = false

        func encode() -> Data {
            var w = Writer()
            w.writeUInt64(1, id)
            w.writeUInt64(2, replyTo)
            w.writeString(3, feature)
            w.writeString(4, type)
            w.writeBytes(5, payload)
            if errorCode != 0 || !errorMessage.isEmpty {
                var ew = Writer()
                ew.writeUInt32(1, errorCode)
                ew.writeString(2, errorMessage)
                w.writeMessage(6, ew.data)
            }
            w.writeBool(7, expectsReply)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 0): guard let v = r.readVarint() else { return nil }; m.id = v
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.replyTo = v
                case (3, 2): guard let s = r.readString() else { return nil }; m.feature = s
                case (4, 2): guard let s = r.readString() else { return nil }; m.type = s
                case (5, 2): guard let d = r.readData() else { return nil }; m.payload = d
                case (6, 2):
                    guard let ed = r.readData() else { return nil }
                    var er = Reader(ed)
                    while let (ef, ewt) = er.readTag() {
                        switch (ef, ewt) {
                        case (1, 0): if let v = er.readVarint() { m.errorCode = UInt32(truncatingIfNeeded: v) }
                        case (2, 2): if let s = er.readString() { m.errorMessage = s }
                        default: _ = er.skip(wire: ewt)
                        }
                    }
                case (7, 0): guard let v = r.readVarint() else { return nil }; m.expectsReply = (v != 0)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct Hello: Equatable, Sendable {
        var device = DeviceInfo()
        var features: [FeatureSupport] = []
        var listenPort: UInt32 = 47640
        var vpnAddresses: [String] = []
        var wantsVpnAddresses: Bool = false

        func encode() -> Data {
            var w = Writer()
            w.writeMessage(1, device.encode())
            for fs in features { w.writeMessage(2, fs.encode()) }
            w.writeUInt32(3, listenPort)
            w.writeRepeatedString(4, vpnAddresses)
            w.writeBool(5, wantsVpnAddresses)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let d = r.readData(), let dev = DeviceInfo.decode(d) else { return nil }; m.device = dev
                case (2, 2): guard let d = r.readData(), let fs = FeatureSupport.decode(d) else { return nil }; m.features.append(fs)
                case (3, 0): guard let v = r.readVarint() else { return nil }; m.listenPort = UInt32(truncatingIfNeeded: v)
                case (4, 2): guard let s = r.readString() else { return nil }; m.vpnAddresses.append(s)
                case (5, 0): guard let v = r.readVarint() else { return nil }; m.wantsVpnAddresses = (v != 0)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct PairingRequest: Equatable, Sendable {
        var device = DeviceInfo()
        var proof = Data()
        var commitment = Data()
        var alsoDevices: [String] = []

        func encode() -> Data {
            var w = Writer()
            w.writeMessage(1, device.encode())
            w.writeBytes(2, proof)
            w.writeBytes(3, commitment)
            w.writeRepeatedString(4, alsoDevices)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let d = r.readData(), let dev = DeviceInfo.decode(d) else { return nil }; m.device = dev
                case (2, 2): guard let d = r.readData() else { return nil }; m.proof = d
                case (3, 2): guard let d = r.readData() else { return nil }; m.commitment = d
                case (4, 2): guard let s = r.readString() else { return nil }; m.alsoDevices.append(s)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct PairingResponse: Equatable, Sendable {
        var result: UInt32 = 0 // 1=ACCEPTED, 2=REJECTED, 3=EXPIRED, 4=BAD_PROOF, 5=TIMED_OUT
        var device = DeviceInfo()
        var proof = Data()

        func encode() -> Data {
            var w = Writer()
            w.writeUInt32(1, result)
            w.writeMessage(2, device.encode())
            w.writeBytes(3, proof)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 0): guard let v = r.readVarint() else { return nil }; m.result = UInt32(truncatingIfNeeded: v)
                case (2, 2): guard let d = r.readData(), let dev = DeviceInfo.decode(d) else { return nil }; m.device = dev
                case (3, 2): guard let d = r.readData() else { return nil }; m.proof = d
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct ClipPush: Equatable, Sendable {
        var id: String = ""
        var kind: UInt32 = 1
        var text: String = ""
        var image = Data()
        var imageMime: String = ""
        var createdAtMs: Int64 = 0
        var sourceDeviceId: String = ""
        var sensitive: Bool = false
        var contentHash = Data()
        var expiresInMs: Int64 = 0

        func encode() -> Data {
            var item = Writer()
            item.writeString(1, id)
            item.writeUInt32(2, kind)
            item.writeString(3, text)
            item.writeBytes(4, image)
            item.writeString(5, imageMime)
            item.writeInt64(6, createdAtMs)
            item.writeString(7, sourceDeviceId)
            item.writeBool(8, sensitive)
            item.writeBytes(9, contentHash)

            var push = Writer()
            push.writeMessage(1, item.data)
            push.writeInt64(2, expiresInMs)
            return push.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2):
                    guard let idata = r.readData() else { return nil }
                    var ir = Reader(idata)
                    while let (ifield, iwt) = ir.readTag() {
                        switch (ifield, iwt) {
                        case (1, 2): if let s = ir.readString() { m.id = s }
                        case (2, 0): if let v = ir.readVarint() { m.kind = UInt32(truncatingIfNeeded: v) }
                        case (3, 2): if let s = ir.readString() { m.text = s }
                        case (4, 2): if let d = ir.readData() { m.image = d }
                        case (5, 2): if let s = ir.readString() { m.imageMime = s }
                        case (6, 0): if let v = ir.readVarint() { m.createdAtMs = Int64(bitPattern: v) }
                        case (7, 2): if let s = ir.readString() { m.sourceDeviceId = s }
                        case (8, 0): if let v = ir.readVarint() { m.sensitive = (v != 0) }
                        case (9, 2): if let d = ir.readData() { m.contentHash = d }
                        default: _ = ir.skip(wire: iwt)
                        }
                    }
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.expiresInMs = Int64(bitPattern: v)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct FileInfo: Equatable, Sendable {
        var name: String = ""
        var size: UInt64 = 0
        var mime: String = "application/octet-stream"
        var sha256 = Data()
        var folder: String = ""
        var modifiedMs: Int64 = 0

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, name)
            w.writeUInt64(2, size)
            w.writeString(3, mime)
            w.writeBytes(4, sha256)
            w.writeString(5, folder)
            w.writeInt64(6, modifiedMs)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.name = s
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.size = v
                case (3, 2): guard let s = r.readString() else { return nil }; m.mime = s
                case (4, 2): guard let d = r.readData() else { return nil }; m.sha256 = d
                case (5, 2): guard let s = r.readString() else { return nil }; m.folder = s
                case (6, 0): guard let v = r.readVarint() else { return nil }; m.modifiedMs = Int64(bitPattern: v)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct TransferOffer: Equatable, Sendable {
        var transferId: String = ""
        var files: [FileInfo] = []
        var text: String = ""
        var chunkSize: UInt32 = 262_144

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, transferId)
            for f in files { w.writeMessage(2, f.encode()) }
            w.writeString(3, text)
            w.writeUInt32(4, chunkSize)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.transferId = s
                case (2, 2): guard let d = r.readData(), let fi = FileInfo.decode(d) else { return nil }; m.files.append(fi)
                case (3, 2): guard let s = r.readString() else { return nil }; m.text = s
                case (4, 0): guard let v = r.readVarint() else { return nil }; m.chunkSize = UInt32(truncatingIfNeeded: v)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct TransferAnswer: Equatable, Sendable {
        var transferId: String = ""
        var accepted: Bool = false
        var reason: UInt32 = 0
        var fileIndex: UInt32 = 0
        var offset: UInt64 = 0

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, transferId)
            w.writeBool(2, accepted)
            w.writeUInt32(3, reason)
            w.writeUInt32(4, fileIndex)
            w.writeUInt64(5, offset)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.transferId = s
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.accepted = (v != 0)
                case (3, 0): guard let v = r.readVarint() else { return nil }; m.reason = UInt32(truncatingIfNeeded: v)
                case (4, 0): guard let v = r.readVarint() else { return nil }; m.fileIndex = UInt32(truncatingIfNeeded: v)
                case (5, 0): guard let v = r.readVarint() else { return nil }; m.offset = v
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct Chunk: Equatable, Sendable {
        var transferId: String = ""
        var fileIndex: UInt32 = 0
        var offset: UInt64 = 0
        var data = Data()

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, transferId)
            w.writeUInt32(2, fileIndex)
            w.writeUInt64(3, offset)
            w.writeBytes(4, data)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.transferId = s
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.fileIndex = UInt32(truncatingIfNeeded: v)
                case (3, 0): guard let v = r.readVarint() else { return nil }; m.offset = v
                case (4, 2): guard let d = r.readData() else { return nil }; m.data = d
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct FileComplete: Equatable, Sendable {
        var transferId: String = ""
        var fileIndex: UInt32 = 0
        var sha256 = Data()

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, transferId)
            w.writeUInt32(2, fileIndex)
            w.writeBytes(3, sha256)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.transferId = s
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.fileIndex = UInt32(truncatingIfNeeded: v)
                case (3, 2): guard let d = r.readData() else { return nil }; m.sha256 = d
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }

    struct FileVerified: Equatable, Sendable {
        var transferId: String = ""
        var fileIndex: UInt32 = 0
        var ok: Bool = false
        var reason: UInt32 = 0

        func encode() -> Data {
            var w = Writer()
            w.writeString(1, transferId)
            w.writeUInt32(2, fileIndex)
            w.writeBool(3, ok)
            w.writeUInt32(4, reason)
            return w.data
        }

        static func decode(_ data: Data) -> Self? {
            var r = Reader(data)
            var m = Self()
            while let (f, wt) = r.readTag() {
                switch (f, wt) {
                case (1, 2): guard let s = r.readString() else { return nil }; m.transferId = s
                case (2, 0): guard let v = r.readVarint() else { return nil }; m.fileIndex = UInt32(truncatingIfNeeded: v)
                case (3, 0): guard let v = r.readVarint() else { return nil }; m.ok = (v != 0)
                case (4, 0): guard let v = r.readVarint() else { return nil }; m.reason = UInt32(truncatingIfNeeded: v)
                default: guard r.skip(wire: wt) else { return nil }
                }
            }
            return m
        }
    }
}

// MARK: - LocalSend v2.1 HTTP LAN Receiver Interop Rules (Zero Dependencies)

enum LocalSendInteropRules {
    static let maxHeaderBytes = 16_384
    static let maxJSONBodyBytes = 262_144
    static let diskReserveBytes: UInt64 = 67_108_864 // 64 MiB

    static func hasSufficientDiskSpace(requiredBytes: UInt64, availableBytes: UInt64, reserveBytes: UInt64 = diskReserveBytes) -> Bool {
        let (sum, overflow) = requiredBytes.addingReportingOverflow(reserveBytes)
        if overflow { return false }
        return sum <= availableBytes
    }

    /// Accepts only RFC1918 IPv4, link-local, loopback, or IPv6 ULA/link-local addresses (never public WAN).
    static func isPrivateLANHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasPrefix("::ffff:") {
            host = String(host.dropFirst("::ffff:".count))
        }
        if host == "127.0.0.1" || host == "::1" || host == "localhost" {
            return true
        }
        let v4Parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if v4Parts.count == 4, let a = UInt8(v4Parts[0]), let b = UInt8(v4Parts[1]),
           UInt8(v4Parts[2]) != nil, UInt8(v4Parts[3]) != nil {
            if a == 10 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 169 && b == 254 { return true }
            if a == 127 { return true }
            return false
        }
        if host.contains(":") {
            if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
                return true
            }
        }
        return false
    }

    struct PrepareFileEntry: Equatable, Sendable {
        var id: String
        var fileName: String
        var size: UInt64
        var fileType: String
        var preview: String?
    }

    struct PrepareUploadRequest: Equatable, Sendable {
        var senderAlias: String
        var files: [PrepareFileEntry]
    }

    static func buildInfoJSON(alias: String, deviceModel: String, fingerprint: String, port: UInt16) -> Data {
        let obj: [String: Any] = [
            "alias": alias,
            "version": "2.1",
            "deviceModel": deviceModel,
            "deviceType": "desktop",
            "fingerprint": fingerprint,
            "port": Int(port),
            "protocol": "http",
            "download": false,
        ]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func parsePrepareUpload(_ body: Data) -> PrepareUploadRequest? {
        guard !body.isEmpty, body.count <= maxJSONBodyBytes,
              let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let filesDict = root["files"] as? [String: [String: Any]], !filesDict.isEmpty else {
            return nil
        }
        let info = root["info"] as? [String: Any]
        let alias = (info?["alias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = (alias?.isEmpty == false) ? alias! : "LocalSend"

        var parsedFiles: [PrepareFileEntry] = []
        for (key, item) in filesDict.sorted(by: { $0.key < $1.key }) {
            let id = (item["id"] as? String) ?? key
            guard let name = item["fileName"] as? String, !name.isEmpty, !id.isEmpty else { return nil }
            let rawSize = (item["size"] as? NSNumber)?.int64Value ?? -1
            guard rawSize >= 0 else { return nil }
            let ftype = (item["fileType"] as? String) ?? "application/octet-stream"
            let preview = item["preview"] as? String
            parsedFiles.append(PrepareFileEntry(
                id: id,
                fileName: name,
                size: UInt64(rawSize),
                fileType: ftype,
                preview: preview
            ))
        }
        return PrepareUploadRequest(senderAlias: sender, files: parsedFiles)
    }

    static func buildPrepareUploadResponse(sessionID: String, tokensByFileID: [String: String]) -> Data {
        let obj: [String: Any] = [
            "sessionId": sessionID,
            "files": tokensByFileID,
        ]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    struct ParsedHTTPHead: Equatable, Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var contentLength: Int
        var bodyStartOffset: Int
    }

    /// Parses an HTTP/1.x request head once `\r\n\r\n` has arrived. Returns `nil` if incomplete or malformed.
    static func parseHTTPRequestHead(_ buffer: Data) -> ParsedHTTPHead? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let searchSlice = buffer.prefix(maxHeaderBytes)
        guard let range = searchSlice.range(of: delimiter) else { return nil }
        let headData = buffer[buffer.startIndex..<range.lowerBound]
        guard let headText = String(data: headData, encoding: .utf8) else { return nil }
        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var contentLength = 0
        for headerLine in lines.dropFirst() {
            guard let colon = headerLine.firstIndex(of: ":") else { continue }
            let k = headerLine[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = headerLine[headerLine.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if k == "content-length", let len = Int(v), len >= 0 {
                contentLength = len
            }
        }

        let comps = URLComponents(string: "http://localhost" + (rawTarget.hasPrefix("/") ? rawTarget : "/" + rawTarget))
        let cleanPath = comps?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            if let val = item.value { query[item.name] = val }
        }
        return ParsedHTTPHead(
            method: method,
            path: cleanPath,
            query: query,
            contentLength: contentLength,
            bodyStartOffset: range.upperBound - buffer.startIndex
        )
    }
}
