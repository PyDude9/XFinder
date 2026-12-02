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
}
