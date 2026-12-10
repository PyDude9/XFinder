import Foundation
import Security

/// Safe Swift wrapper around the pure-Rust `xf-devicehub` C-ABI (`libxfinder_core.a`).
enum DeviceHubRustBridge {

    private static func consumeString(_ buf: XfByteBuf) -> String? {
        defer { xf_buf_free(buf) }
        guard let ptr = buf.ptr, buf.len > 0 else { return buf.len == 0 ? "" : nil }
        let data = Data(bytes: ptr, count: buf.len)
        return String(data: data, encoding: .utf8)
    }

    private static func consumeData(_ buf: XfByteBuf) -> Data {
        defer { xf_buf_free(buf) }
        guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
        return Data(bytes: ptr, count: buf.len)
    }

    static func csprngBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        return Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    static func x25519PublicKey(secretKey32: Data) -> Data? {
        guard secretKey32.count == 32 else { return nil }
        var out = [UInt8](repeating: 0, count: 32)
        let ok = secretKey32.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return xf_dh_x25519_pubkey(base, &out)
        }
        return ok ? Data(out) : nil
    }

    static func deviceID(publicKey32: Data) -> String? {
        guard publicKey32.count == 32 else { return nil }
        var out = [UInt8](repeating: 0, count: 16)
        let ok = publicKey32.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return xf_dh_device_id(base, &out)
        }
        guard ok else { return nil }
        return String(bytes: out, encoding: .utf8)
    }

    static func sha256(_ data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        _ = data.withUnsafeBytes { raw in
            xf_dh_sha256(raw.bindMemory(to: UInt8.self).baseAddress, data.count, &out)
        }
        return Data(out)
    }

    static func sasSixDigits(handshakeHash: Data, reqNonce: Data, ansNonce: Data) -> String? {
        guard handshakeHash.count == 32, reqNonce.count == 16, ansNonce.count == 16 else { return nil }
        var out = [UInt8](repeating: 0, count: 6)
        let ok = handshakeHash.withUnsafeBytes { hRaw in
            reqNonce.withUnsafeBytes { rRaw in
                ansNonce.withUnsafeBytes { aRaw -> Bool in
                    guard let hp = hRaw.bindMemory(to: UInt8.self).baseAddress,
                          let rp = rRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ap = aRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    return xf_dh_sas_six_digits(hp, rp, ap, &out)
                }
            }
        }
        guard ok else { return nil }
        return String(bytes: out, encoding: .utf8)
    }

    static func verifySASCommitment(revealedNonce: Data, commitment: Data) -> Bool {
        revealedNonce.withUnsafeBytes { rRaw in
            commitment.withUnsafeBytes { cRaw in
                xf_dh_verify_sas_commitment(
                    rRaw.bindMemory(to: UInt8.self).baseAddress, revealedNonce.count,
                    cRaw.bindMemory(to: UInt8.self).baseAddress, commitment.count
                )
            }
        }
    }

    static func offerProof(secret16: Data, handshakeHash32: Data, isResponse: Bool) -> Data? {
        guard secret16.count == 16, handshakeHash32.count == 32 else { return nil }
        var out = [UInt8](repeating: 0, count: 32)
        let ok = secret16.withUnsafeBytes { sRaw in
            handshakeHash32.withUnsafeBytes { hRaw -> Bool in
                guard let sp = sRaw.bindMemory(to: UInt8.self).baseAddress,
                      let hp = hRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return xf_dh_offer_proof(sp, hp, isResponse, &out)
            }
        }
        return ok ? Data(out) : nil
    }

    static func verifyOfferProof(secret16: Data, handshakeHash32: Data, isResponse: Bool, proof: Data) -> Bool {
        guard secret16.count == 16, handshakeHash32.count == 32 else { return false }
        return secret16.withUnsafeBytes { sRaw in
            handshakeHash32.withUnsafeBytes { hRaw in
                proof.withUnsafeBytes { pRaw -> Bool in
                    guard let sp = sRaw.bindMemory(to: UInt8.self).baseAddress,
                          let hp = hRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    return xf_dh_verify_offer_proof(
                        sp, hp, isResponse,
                        pRaw.bindMemory(to: UInt8.self).baseAddress, proof.count
                    )
                }
            }
        }
    }

    struct DecodedAnnounce: Decodable, Equatable, Sendable {
        var protocolVersion: UInt32
        var deviceId: String
        var name: String
        var platform: UInt32
        var formFactor: UInt32
        var port: UInt32
        var reply: Bool
    }

    static func encodeUDPAnnounce(
        deviceID: String,
        name: String,
        platform: UInt32 = 3,
        formFactor: UInt32,
        port: UInt16,
        isReply: Bool
    ) -> Data? {
        let idUTF8 = Array(deviceID.utf8)
        let nameUTF8 = Array(name.utf8)
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = idUTF8.withUnsafeBufferPointer { idBuf in
            nameUTF8.withUnsafeBufferPointer { nameBuf in
                xf_dh_encode_udp_announce(
                    idBuf.baseAddress, idBuf.count,
                    nameBuf.baseAddress, nameBuf.count,
                    platform, formFactor, UInt32(port), isReply, &out
                )
            }
        }
        guard ok else { xf_buf_free(out); return nil }
        return consumeData(out)
    }

    static func decodeUDPAnnounce(_ packet: Data) -> DecodedAnnounce? {
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = packet.withUnsafeBytes { raw in
            xf_dh_decode_udp_announce_json(raw.bindMemory(to: UInt8.self).baseAddress, packet.count, &out)
        }
        guard ok else { xf_buf_free(out); return nil }
        let jsonData = consumeData(out)
        return try? JSONDecoder().decode(DecodedAnnounce.self, from: jsonData)
    }

    struct ParsedPairOffer: Decodable, Equatable, Sendable {
        var protocolVersion: UInt32
        var deviceId: String
        var name: String
        var platform: UInt32
        var hosts: [String]
        var port: UInt32
        var staticPublicKeyHex: String
        var secretHex: String
        var expiresAtMs: UInt64

        var staticPublicKey: Data? { Self.hexDecode(staticPublicKeyHex) }
        var secret: Data? { Self.hexDecode(secretHex) }

        private static func hexDecode(_ hex: String) -> Data? {
            guard hex.count % 2 == 0 else { return nil }
            var out: [UInt8] = []
            out.reserveCapacity(hex.count / 2)
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2)
                guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
                out.append(b)
                idx = next
            }
            return Data(out)
        }
    }

    static func makePairURI(
        deviceID: String,
        name: String,
        hosts: [String],
        port: UInt16,
        publicKey32: Data,
        secret16: Data,
        expiresAtMs: UInt64
    ) -> String? {
        guard publicKey32.count == 32, secret16.count == 16 else { return nil }
        let idUTF8 = Array(deviceID.utf8)
        let nameUTF8 = Array(name.utf8)
        let hostJoined = Array(hosts.joined(separator: ",").utf8)
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = idUTF8.withUnsafeBufferPointer { idB in
            nameUTF8.withUnsafeBufferPointer { nmB in
                hostJoined.withUnsafeBufferPointer { hsB in
                    publicKey32.withUnsafeBytes { pkRaw in
                        secret16.withUnsafeBytes { scRaw -> Bool in
                            guard let pkP = pkRaw.bindMemory(to: UInt8.self).baseAddress,
                                  let scP = scRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                            return xf_dh_make_pair_uri(
                                idB.baseAddress, idB.count,
                                nmB.baseAddress, nmB.count,
                                hsB.baseAddress, hsB.count,
                                UInt32(port), pkP, scP, expiresAtMs, &out
                            )
                        }
                    }
                }
            }
        }
        guard ok else { xf_buf_free(out); return nil }
        return consumeString(out)
    }

    static func parsePairURI(_ uri: String) -> ParsedPairOffer? {
        let utf8 = Array(uri.utf8)
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = utf8.withUnsafeBufferPointer { buf in
            xf_dh_parse_pair_uri_json(buf.baseAddress, buf.count, &out)
        }
        guard ok else { xf_buf_free(out); return nil }
        let jsonData = consumeData(out)
        return try? JSONDecoder().decode(ParsedPairOffer.self, from: jsonData)
    }

    static func sanitizeDropRelativePath(folder: String, filename: String) -> String? {
        let fUTF8 = Array(folder.utf8)
        let nUTF8 = Array(filename.utf8)
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = fUTF8.withUnsafeBufferPointer { fB in
            nUTF8.withUnsafeBufferPointer { nB in
                xf_dh_sanitize_drop_path(fB.baseAddress, fB.count, nB.baseAddress, nB.count, &out)
            }
        }
        guard ok else { xf_buf_free(out); return nil }
        return consumeString(out)
    }

    static func wolMagicPacket(macAddress: String) -> Data? {
        let mUTF8 = Array(macAddress.utf8)
        var out = [UInt8](repeating: 0, count: 102)
        let ok = mUTF8.withUnsafeBufferPointer { mB in
            xf_dh_wol_magic_packet(mB.baseAddress, mB.count, &out)
        }
        return ok ? Data(out) : nil
    }

    static func isSafeHandoffURI(_ uri: String) -> Bool {
        let uUTF8 = Array(uri.utf8)
        return uUTF8.withUnsafeBufferPointer { uB in
            xf_dh_is_safe_handoff_uri(uB.baseAddress, uB.count)
        }
    }

    static func extractOTP(title: String, body: String) -> String? {
        let tUTF8 = Array(title.utf8)
        let bUTF8 = Array(body.utf8)
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = tUTF8.withUnsafeBufferPointer { tB in
            bUTF8.withUnsafeBufferPointer { bB in
                xf_dh_extract_otp(tB.baseAddress, tB.count, bB.baseAddress, bB.count, &out)
            }
        }
        guard ok else { xf_buf_free(out); return nil }
        return consumeString(out)
    }

    static func isCorporateVPNHijackingLAN(targetIP: String, routeInterface: String) -> Bool {
        let ipUTF8 = Array(targetIP.utf8)
        let ifUTF8 = Array(routeInterface.utf8)
        return ipUTF8.withUnsafeBufferPointer { ipB in
            ifUTF8.withUnsafeBufferPointer { ifB in
                xf_dh_is_vpn_hijacking_lan(ipB.baseAddress, ipB.count, ifB.baseAddress, ifB.count)
            }
        }
    }

    static func anonymizeIPv4(_ ip: String) -> String {
        let ipUTF8 = Array(ip.utf8)
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = ipUTF8.withUnsafeBufferPointer { ipB in
            xf_dh_anonymize_ipv4(ipB.baseAddress, ipB.count, &out)
        }
        guard ok else { xf_buf_free(out); return "x.x.x.x" }
        return consumeString(out) ?? "x.x.x.x"
    }
}

/// Stateful Noise_XX_25519_ChaChaPoly_SHA256 channel handle backed by `libxfinder_core.a`
/// (owned privately inside `@MainActor DeviceSession`).
final class RustNoiseChannel {
    private var raw: OpaquePointer?

    init?(isInitiator: Bool, staticPrivateKey32: Data) {
        guard staticPrivateKey32.count == 32 else { return nil }
        let eph = DeviceHubRustBridge.csprngBytes(32)
        let handle = staticPrivateKey32.withUnsafeBytes { sRaw in
            eph.withUnsafeBytes { eRaw -> OpaquePointer? in
                guard let sp = sRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ep = eRaw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return xf_noise_new(isInitiator, sp, ep)
            }
        }
        guard let handle else { return nil }
        self.raw = handle
    }

    deinit {
        if let raw {
            xf_noise_free(raw)
        }
    }

    var isTransport: Bool {
        guard let raw else { return false }
        return xf_noise_is_transport(raw)
    }

    var remoteStaticPublicKey: Data? {
        guard let raw else { return nil }
        var out = [UInt8](repeating: 0, count: 32)
        guard xf_noise_remote_pubkey(raw, &out) else { return nil }
        return Data(out)
    }

    var handshakeHash: Data? {
        guard let raw else { return nil }
        var out = [UInt8](repeating: 0, count: 32)
        guard xf_noise_handshake_hash(raw, &out) else { return nil }
        return Data(out)
    }

    func writeHandshakeFrame() -> Data? {
        guard let raw else { return nil }
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        guard xf_noise_write_handshake(raw, &out) else {
            xf_buf_free(out)
            return nil
        }
        defer { xf_buf_free(out) }
        guard let ptr = out.ptr, out.len > 0 else { return nil }
        return Data(bytes: ptr, count: out.len)
    }

    func readHandshakeRecord(_ recordBody: Data) -> Bool {
        guard let raw else { return false }
        return recordBody.withUnsafeBytes { rRaw in
            xf_noise_read_handshake(raw, rRaw.bindMemory(to: UInt8.self).baseAddress, recordBody.count)
        }
    }

    func sealEnvelope(_ envelopeBytes: Data, paired: Bool) -> Data? {
        guard let raw else { return nil }
        var out = XfByteBuf(ptr: nil, len: 0, cap: 0)
        let ok = envelopeBytes.withUnsafeBytes { eRaw in
            xf_noise_seal_envelope(raw, eRaw.bindMemory(to: UInt8.self).baseAddress, envelopeBytes.count, paired, &out)
        }
        guard ok else { xf_buf_free(out); return nil }
        defer { xf_buf_free(out) }
        guard let ptr = out.ptr, out.len > 0 else { return nil }
        return Data(bytes: ptr, count: out.len)
    }

    func feedTransportRecord(_ recordBody: Data, paired: Bool) -> [Data]? {
        guard let raw else { return nil }
        let ok = recordBody.withUnsafeBytes { rRaw in
            xf_noise_feed_transport_record(raw, rRaw.bindMemory(to: UInt8.self).baseAddress, recordBody.count, paired)
        }
        guard ok else { return nil }
        var envelopes: [Data] = []
        while true {
            var envBuf = XfByteBuf(ptr: nil, len: 0, cap: 0)
            guard xf_noise_pop_envelope(raw, &envBuf) else {
                xf_buf_free(envBuf)
                break
            }
            if let ptr = envBuf.ptr, envBuf.len > 0 {
                envelopes.append(Data(bytes: ptr, count: envBuf.len))
            } else {
                envelopes.append(Data())
            }
            xf_buf_free(envBuf)
        }
        return envelopes
    }
}
