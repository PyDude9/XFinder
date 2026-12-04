import XCTest
import Foundation

final class DeviceHubRulesTests: XCTestCase {

    func testDeviceIDMatchesCleanRoomVector() {
        let hex = "222bd01c274050f05d188382b9ead47d24407794515af5be557cd17baa97873c"
        var bytes: [UInt8] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            bytes.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }
        let id = DeviceHubRules.deriveDeviceID(fromPublicKey: Data(bytes))
        XCTAssertEqual(id, "aleqetvlb6nkhnge")
        XCTAssertEqual(DeviceHubRules.groupedDeviceID(id), "aleq-etvl-b6nk-hnge")
        XCTAssertEqual(DeviceHubRules.shortSuffix(id), "HNGE")
    }

    func testClipboardEchoSuppressionAndOfflineGraceSlot() {
        var gate = DeviceHubRules.ClipboardSyncGate()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = Data("hello from iPhone".utf8)
        let hash = DeviceHubRules.clipContentHash(kind: .text, payload: payload)

        gate.recordInbound(hash: hash, now: t0)
        XCTAssertTrue(gate.shouldSuppressOutbound(hash: hash, now: t0.addingTimeInterval(5)), "inbound clip must not bounce back")
        XCTAssertFalse(gate.shouldSuppressOutbound(hash: hash, now: t0.addingTimeInterval(20)), "echo TTL expires after 15s")

        let clip = DeviceHubRules.OutboundClip(
            kind: .text,
            text: "offline copy",
            imageBytes: Data(),
            imageMime: "",
            contentHash: hash,
            createdAtMs: 1_700_000_000_000
        )
        gate.storeOfflineGrace(clip, now: t0)
        XCTAssertEqual(gate.popValidOfflineGrace(now: t0.addingTimeInterval(90)), clip, "within 2-minute grace window")

        gate.storeOfflineGrace(clip, now: t0)
        XCTAssertNil(gate.popValidOfflineGrace(now: t0.addingTimeInterval(150)), "expired past 2-minute grace window")
    }

    func testProtoWireCodecRoundtripAndUniqueFileNaming() {
        let env = FerretProto.Envelope(
            id: 99,
            replyTo: 41,
            feature: "drop",
            type: "ferret.drop.v1.TransferOffer",
            payload: FerretProto.TransferOffer(
                transferId: "tx-1",
                files: [
                    FerretProto.FileInfo(
                        name: "report.pdf",
                        size: 4096,
                        mime: "application/pdf",
                        sha256: Data(repeating: 0xAB, count: 32),
                        folder: "Docs/Q4",
                        modifiedMs: 1_796_200_000_000
                    ),
                ],
                text: "",
                chunkSize: 262_144
            ).encode(),
            expectsReply: true
        )
        let decoded = FerretProto.Envelope.decode(env.encode())
        XCTAssertEqual(decoded, env)
        let decodedOffer = FerretProto.TransferOffer.decode(decoded!.payload)
        XCTAssertEqual(decodedOffer?.files.first?.folder, "Docs/Q4")
        XCTAssertEqual(decodedOffer?.files.first?.size, 4096)

        let unique = DeviceHubRules.uniqueFileName("archive.tar.gz") { cand in
            cand == "archive.tar.gz" || cand == "archive (1).tar.gz"
        }
        XCTAssertEqual(unique, "archive (2).tar.gz")
    }

    func testLocalSendInteropPrivateLANGuardDiskReserveAndHTTPParser() throws {
        // Private LAN guard accepts RFC1918, link-local, ULA, loopback and rejects public WAN
        XCTAssertTrue(LocalSendInteropRules.isPrivateLANHost("192.168.1.42"))
        XCTAssertTrue(LocalSendInteropRules.isPrivateLANHost("10.0.4.15"))
        XCTAssertTrue(LocalSendInteropRules.isPrivateLANHost("172.20.10.2"))
        XCTAssertTrue(LocalSendInteropRules.isPrivateLANHost("fe80::1c2b:3aff:fe4d:5e6f%en0"))
        XCTAssertTrue(LocalSendInteropRules.isPrivateLANHost("::ffff:192.168.0.9"))
        XCTAssertFalse(LocalSendInteropRules.isPrivateLANHost("8.8.8.8"))
        XCTAssertFalse(LocalSendInteropRules.isPrivateLANHost("172.32.0.1"))
        XCTAssertFalse(LocalSendInteropRules.isPrivateLANHost("203.0.113.5"))

        // Disk capacity reserve (64 MiB)
        XCTAssertTrue(LocalSendInteropRules.hasSufficientDiskSpace(requiredBytes: 10_000_000, availableBytes: 100_000_000))
        XCTAssertFalse(LocalSendInteropRules.hasSufficientDiskSpace(requiredBytes: 50_000_000, availableBytes: 100_000_000))
        XCTAssertFalse(LocalSendInteropRules.hasSufficientDiskSpace(requiredBytes: UInt64.max, availableBytes: UInt64.max))

        // Prepare-upload parser + info builder + HTTP request head parser
        let info = LocalSendInteropRules.buildInfoJSON(alias: "MacBook Pro", deviceModel: "Mac", fingerprint: "fp1", port: 53317)
        let infoObj = try XCTUnwrap(JSONSerialization.jsonObject(with: info) as? [String: Any])
        XCTAssertEqual(infoObj["version"] as? String, "2.1")
        XCTAssertEqual(infoObj["port"] as? Int, 53317)

        let prepRaw = Data(#"{"info":{"alias":"iPhone 16"},"files":{"f1":{"id":"f1","fileName":"IMG_001.JPG","size":2048,"fileType":"image/jpeg"}}}"#.utf8)
        let prep = try XCTUnwrap(LocalSendInteropRules.parsePrepareUpload(prepRaw))
        XCTAssertEqual(prep.senderAlias, "iPhone 16")
        XCTAssertEqual(prep.files.count, 1)
        XCTAssertEqual(prep.files[0].fileName, "IMG_001.JPG")
        XCTAssertEqual(prep.files[0].size, 2048)

        let httpPacket = Data("POST /api/localsend/v2/upload?sessionId=s1&fileId=f1&token=t99 HTTP/1.1\r\nHost: 192.168.1.10:53317\r\nContent-Length: 5\r\n\r\nhello".utf8)
        let head = try XCTUnwrap(LocalSendInteropRules.parseHTTPRequestHead(httpPacket))
        XCTAssertEqual(head.method, "POST")
        XCTAssertEqual(head.path, "/api/localsend/v2/upload")
        XCTAssertEqual(head.query["sessionId"], "s1")
        XCTAssertEqual(head.query["fileId"], "f1")
        XCTAssertEqual(head.query["token"], "t99")
        XCTAssertEqual(head.contentLength, 5)
        XCTAssertEqual(String(decoding: httpPacket[head.bodyStartOffset...], as: UTF8.self), "hello")
    }
}
