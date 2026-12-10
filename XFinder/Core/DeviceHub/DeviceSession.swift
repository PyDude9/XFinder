import Foundation
import Network
import Darwin

/// Discovered LAN / Bonjour peer candidate before or alongside a live Noise session.
struct DiscoveredPeerCandidate: Identifiable, Equatable, Sendable {
    var id: String              // 16-char device ID
    var name: String
    var platform: UInt32
    var formFactor: UInt32
    var host: String
    var port: UInt16
    var lastSeen: Date
}

/// Live `NWConnection` + `RustNoiseChannel` session handling the 3-step `Noise_XX` handshake
/// (`prologue = "ferret/1"`) and `uint16_be` framed encrypted `Envelope` stream.
@MainActor
final class DeviceSession: Identifiable {
    let id = UUID()
    let isInitiator: Bool
    let remoteHostHint: String
    let remotePortHint: UInt16

    private let connection: NWConnection
    private let noise: RustNoiseChannel
    private var readBuffer = Data()
    private var nextEnvelopeID: UInt64 = 1
    private(set) var isClosed = false
    private(set) var isTrustedPeer = false
    private(set) var remoteDeviceID: String?
    private(set) var remotePublicKey: Data?
    private(set) var handshakeHash: Data?
    private(set) var lastRTTMs: Int?

    var onHandshakeComplete: ((DeviceSession, Data, String, Data) -> Void)?
    var onEnvelope: ((DeviceSession, FerretProto.Envelope) -> Void)?
    var onClosed: ((DeviceSession) -> Void)?

    init?(
        connection: NWConnection,
        isInitiator: Bool,
        staticPrivateKey32: Data,
        remoteHostHint: String,
        remotePortHint: UInt16
    ) {
        guard let ch = RustNoiseChannel(isInitiator: isInitiator, staticPrivateKey32: staticPrivateKey32) else {
            return nil
        }
        self.connection = connection
        self.isInitiator = isInitiator
        self.noise = ch
        self.remoteHostHint = remoteHostHint
        self.remotePortHint = remotePortHint
    }

    func markTrustedPeer() {
        isTrustedPeer = true
    }

    func updateRTT(_ rttMs: Int) {
        lastRTTMs = max(0, rttMs)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            let failedOrCancelled: Bool = {
                switch state {
                case .failed, .cancelled: return true
                default: return false
                }
            }()
            let becameReady: Bool = {
                if case .ready = state { return true }
                return false
            }()
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                if becameReady {
                    if self.isInitiator {
                        self.sendNextHandshakeStep()
                    }
                    self.pumpReceive()
                } else if failedOrCancelled {
                    self.close()
                }
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    func sendEnvelope(
        feature: String,
        type: String,
        payload: Data,
        replyTo: UInt64 = 0,
        expectsReply: Bool = false
    ) -> UInt64 {
        guard !isClosed, noise.isTransport else { return 0 }
        let envID = nextEnvelopeID
        nextEnvelopeID += 1
        let env = FerretProto.Envelope(
            id: envID,
            replyTo: replyTo,
            feature: feature,
            type: type,
            payload: payload,
            expectsReply: expectsReply
        )
        guard let tcpBytes = noise.sealEnvelope(env.encode(), paired: isTrustedPeer) else {
            close()
            return 0
        }
        connection.send(content: tcpBytes, completion: .contentProcessed { [weak self] err in
            if err != nil {
                Task { @MainActor [weak self] in self?.close() }
            }
        })
        return envID
    }

    func sendGoodbyeAndClose(reason: UInt32) {
        guard !isClosed else { return }
        if noise.isTransport && isTrustedPeer {
            var w = FerretProto.Writer()
            w.writeUInt32(1, reason)
            let env = FerretProto.Envelope(
                id: nextEnvelopeID,
                replyTo: 0,
                feature: "session",
                type: "ferret.v1.Goodbye",
                payload: w.data,
                expectsReply: false
            )
            nextEnvelopeID += 1
            if let tcpBytes = noise.sealEnvelope(env.encode(), paired: true) {
                isClosed = true
                let conn = connection
                conn.send(content: tcpBytes, completion: .contentProcessed { _ in
                    conn.cancel()
                })
                onClosed?(self)
                return
            }
        }
        close()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        connection.cancel()
        onClosed?(self)
    }

    // MARK: - Framing & Handshake State Machine

    private func sendNextHandshakeStep() {
        guard let frame = noise.writeHandshakeFrame() else {
            close()
            return
        }
        let finished = noise.isTransport
        connection.send(content: frame, completion: .contentProcessed { [weak self] err in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                if err != nil {
                    self.close()
                    return
                }
                if finished {
                    self.completeHandshakeTransition()
                }
            }
        })
    }

    private func pumpReceive() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                if let data, !data.isEmpty {
                    self.handleIncomingBytes(data)
                }
                if isComplete || error != nil {
                    self.close()
                } else {
                    self.pumpReceive()
                }
            }
        }
    }

    private func handleIncomingBytes(_ chunk: Data) {
        readBuffer.append(chunk)
        if readBuffer.count > 70_000_000 {
            close()
            return
        }
        while !isClosed, readBuffer.count >= 2 {
            let b0 = UInt16(readBuffer[readBuffer.startIndex])
            let b1 = UInt16(readBuffer[readBuffer.index(after: readBuffer.startIndex)])
            let frameLen = Int((b0 << 8) | b1)
            if frameLen == 0 {
                close()
                return
            }
            guard readBuffer.count >= 2 + frameLen else { break }
            let start = readBuffer.index(readBuffer.startIndex, offsetBy: 2)
            let end = readBuffer.index(start, offsetBy: frameLen)
            let recordBody = Data(readBuffer[start..<end])
            readBuffer.removeSubrange(readBuffer.startIndex..<end)

            if !noise.isTransport {
                guard noise.readHandshakeRecord(recordBody) else {
                    close()
                    return
                }
                if noise.isTransport {
                    completeHandshakeTransition()
                } else {
                    sendNextHandshakeStep()
                }
            } else {
                guard let rawEnvelopes = noise.feedTransportRecord(recordBody, paired: isTrustedPeer) else {
                    close()
                    return
                }
                for raw in rawEnvelopes {
                    guard let env = FerretProto.Envelope.decode(raw) else {
                        close()
                        return
                    }
                    // Stranger channels may ONLY speak `feature == "pairing"`.
                    if !isTrustedPeer && env.feature != "pairing" {
                        close()
                        return
                    }
                    onEnvelope?(self, env)
                }
            }
        }
    }

    private func completeHandshakeTransition() {
        guard let pub = noise.remoteStaticPublicKey,
              let h = noise.handshakeHash,
              let devID = DeviceHubRustBridge.deviceID(publicKey32: pub) else {
            close()
            return
        }
        self.remotePublicKey = pub
        self.remoteDeviceID = devID
        self.handshakeHash = h
        onHandshakeComplete?(self, pub, devID, h)
    }
}

/// Manages TCP Listener (`47640` with fallback `47642..47649`), Bonjour `_ferret._tcp`,
/// and event-driven UDP Multicast (`239.255.70.84:47641` `"FRT\x01"`). Zero polling when off.
@MainActor
final class DeviceDiscoveryService {
    private var tcpListener: NWListener?
    private var bonjourBrowser: NWBrowser?
    private var udpFD: Int32 = -1
    private var udpReadSource: DispatchSourceRead?

    private(set) var listeningPort: UInt16 = 0
    private(set) var isAdvertisingBonjour = false

    var onInboundConnection: ((NWConnection, String) -> Void)?
    var onDiscoveredCandidate: ((DiscoveredPeerCandidate) -> Void)?
    var onReceivedAnnounce: ((DeviceHubRustBridge.DecodedAnnounce, String) -> Void)?

    func start(
        deviceID: String,
        deviceName: String,
        formFactor: UInt32,
        advertisePublicly: Bool
    ) {
        stop()
        startTCPListener(
            candidatePorts: [DeviceHubRules.defaultTCPPort] + DeviceHubRules.fallbackTCPPorts,
            index: 0,
            deviceID: deviceID,
            deviceName: deviceName,
            formFactor: formFactor,
            advertisePublicly: advertisePublicly
        )
        startBonjourBrowser()
        startUDPAnnounceSocket()
    }

    func stop() {
        tcpListener?.cancel()
        tcpListener = nil
        listeningPort = 0
        isAdvertisingBonjour = false

        bonjourBrowser?.cancel()
        bonjourBrowser = nil

        if let src = udpReadSource {
            src.cancel()
            udpReadSource = nil
        } else if udpFD >= 0 {
            Darwin.close(udpFD)
            udpFD = -1
        }
    }

    func broadcastAnnounce(
        deviceID: String,
        deviceName: String,
        formFactor: UInt32,
        isReply: Bool,
        targetHost: String? = nil
    ) {
        guard udpFD >= 0, listeningPort > 0 else { return }
        guard let packet = DeviceHubRustBridge.encodeUDPAnnounce(
            deviceID: deviceID,
            name: deviceName,
            platform: 3,
            formFactor: formFactor,
            port: listeningPort,
            isReply: isReply
        ) else { return }

        var destinations: [String] = []
        if let targetHost, !targetHost.isEmpty {
            destinations.append(targetHost)
        } else {
            destinations.append(DeviceHubRules.multicastAddress)
            for iface in Self.localIPv4Interfaces() where !iface.broadcast.isEmpty {
                destinations.append(iface.broadcast)
            }
        }
        for host in Set(destinations) {
            Self.sendUDP(fd: udpFD, host: host, port: DeviceHubRules.udpAnnouncePort, payload: packet)
        }
    }

    /// Sends a 102-byte Wake-on-LAN Magic Packet to ports 9 and 7 on subnet broadcast + optional target host.
    static func sendWakeOnLAN(macAddress: String, broadcastHost: String, lastHost: String) -> Bool {
        guard let magic = DeviceHubRustBridge.wolMagicPacket(macAddress: macAddress) else { return false }
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }
        var yes: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var targets: Set<String> = ["255.255.255.255"]
        if !broadcastHost.isEmpty { targets.insert(broadcastHost) }
        if !lastHost.isEmpty { targets.insert(lastHost) }
        for iface in localIPv4Interfaces() where !iface.broadcast.isEmpty {
            targets.insert(iface.broadcast)
        }
        for host in targets {
            sendUDP(fd: sock, host: host, port: 9, payload: magic)
            sendUDP(fd: sock, host: host, port: 7, payload: magic)
        }
        return true
    }

    struct LocalIPv4Interface: Equatable, Sendable {
        var name: String
        var address: String
        var broadcast: String
        var isVPN: Bool
    }

    static func localIPv4Interfaces() -> [LocalIPv4Interface] {
        var result: [LocalIPv4Interface] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let addr = String(cString: hostBuf)
            var bcast = ""
            if (flags & IFF_BROADCAST) != 0, let dst = ptr.pointee.ifa_dstaddr, dst.pointee.sa_family == UInt8(AF_INET) {
                var bBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(dst, socklen_t(dst.pointee.sa_len), &bBuf, socklen_t(bBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    bcast = String(cString: bBuf)
                }
            }
            let isVPN = name.hasPrefix("utun") || name.hasPrefix("tun") || name.hasPrefix("wg")
            result.append(LocalIPv4Interface(name: name, address: addr, broadcast: bcast, isVPN: isVPN))
        }
        return result
    }

    // MARK: - Private Transport Wiring

    private func startTCPListener(
        candidatePorts: [UInt16],
        index: Int,
        deviceID: String,
        deviceName: String,
        formFactor: UInt32,
        advertisePublicly: Bool
    ) {
        guard index < candidatePorts.count,
              let nwPort = NWEndpoint.Port(rawValue: candidatePorts[index]) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: nwPort)

            if advertisePublicly {
                var txt = NWTXTRecord()
                txt["v"] = "1"
                txt["id"] = deviceID
                txt["n"] = deviceName
                txt["p"] = "3"
                txt["f"] = "\(formFactor)"
                listener.service = NWListener.Service(
                    name: deviceID,
                    type: DeviceHubRules.bonjourServiceType,
                    domain: "local.",
                    txtRecord: txt
                )
                isAdvertisingBonjour = true
            } else {
                isAdvertisingBonjour = false
            }

            listener.newConnectionHandler = { [weak self] conn in
                let endpointStr: String = {
                    if case .hostPort(let host, _) = conn.endpoint {
                        return "\(host)"
                    }
                    return ""
                }()
                Task { @MainActor [weak self] in
                    self?.onInboundConnection?(conn, endpointStr)
                }
            }

            let chosenPort = candidatePorts[index]
            listener.stateUpdateHandler = { [weak self] state in
                let didFail: Bool = {
                    if case .failed = state { return true }
                    return false
                }()
                let didReady: Bool = {
                    if case .ready = state { return true }
                    return false
                }()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if didReady {
                        self.listeningPort = chosenPort
                    } else if didFail {
                        self.tcpListener?.cancel()
                        self.tcpListener = nil
                        self.startTCPListener(
                            candidatePorts: candidatePorts,
                            index: index + 1,
                            deviceID: deviceID,
                            deviceName: deviceName,
                            formFactor: formFactor,
                            advertisePublicly: advertisePublicly
                        )
                    }
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
            self.tcpListener = listener
        } catch {
            startTCPListener(
                candidatePorts: candidatePorts,
                index: index + 1,
                deviceID: deviceID,
                deviceName: deviceName,
                formFactor: formFactor,
                advertisePublicly: advertisePublicly
            )
        }
    }

    private func startBonjourBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: DeviceHubRules.bonjourServiceType, domain: "local."), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var parsed: [DiscoveredPeerCandidate] = []
            let now = Date()
            for r in results {
                guard case .bonjour(let txt) = r.metadata else { continue }
                let id = txt["id"] ?? ""
                let name = txt["n"] ?? id
                let p = UInt32(txt["p"] ?? "0") ?? 0
                let f = UInt32(txt["f"] ?? "0") ?? 0
                guard id.count == 16 else { continue }
                parsed.append(DiscoveredPeerCandidate(
                    id: id,
                    name: name,
                    platform: p,
                    formFactor: f,
                    host: "\(id)._ferret._tcp.local.",
                    port: DeviceHubRules.defaultTCPPort,
                    lastSeen: now
                ))
            }
            let snapshot = parsed
            Task { @MainActor [weak self] in
                guard let self else { return }
                for item in snapshot {
                    self.onDiscoveredCandidate?(item)
                }
            }
        }
        browser.start(queue: .global(qos: .utility))
        self.bonjourBrowser = browser
    }

    private func startUDPAnnounceSocket() {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = DeviceHubRules.udpAnnouncePort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOK else {
            Darwin.close(fd)
            return
        }

        var mreq = ip_mreq()
        _ = inet_pton(AF_INET, DeviceHubRules.multicastAddress, &mreq.imr_multiaddr)
        mreq.imr_interface.s_addr = INADDR_ANY.bigEndian
        _ = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))

        self.udpFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.drainUDPSocket()
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        self.udpReadSource = source
    }

    private func drainUDPSocket() {
        guard udpFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &sender) { sPtr in
                sPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(udpFD, &buf, buf.count, 0, saPtr, &senderLen)
                }
            }
            if n <= 0 { break }
            let packet = Data(buf[0..<n])
            guard let decoded = DeviceHubRustBridge.decodeUDPAnnounce(packet) else { continue }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = sender.sin_addr
            let senderIP = inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(ipBuf.count)) != nil
                ? String(cString: ipBuf)
                : ""
            guard !senderIP.isEmpty else { continue }
            onReceivedAnnounce?(decoded, senderIP)
        }
    }

    private static func sendUDP(fd: Int32, host: String, port: UInt16, payload: Data) {
        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &dest.sin_addr) == 1 else { return }
        payload.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            withUnsafePointer(to: &dest) { dPtr in
                dPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    _ = sendto(fd, base, payload.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

/// 5-step live network & corporate VPN hijack diagnostic (`ConnectionDoctor`).
enum ConnectionDoctor {
    struct StepResult: Identifiable, Equatable, Sendable {
        let id = UUID()
        var title: String
        var detail: String
        var passed: Bool
        var warning: Bool
    }

    @MainActor
    static func runDiagnostics(
        isEnabled: Bool,
        listeningPort: UInt16,
        advertisingBonjour: Bool,
        peers: [DeviceKeychainStore.PairedDeviceRecord],
        nearbyCount: Int
    ) async -> (steps: [StepResult], anonymizedReport: String) {
        let ifaces = DeviceDiscoveryService.localIPv4Interfaces()
        let lanIfaces = ifaces.filter { !$0.isVPN }
        let vpnIfaces = ifaces.filter { $0.isVPN }

        var steps: [StepResult] = []
        steps.append(StepResult(
            title: L10n.t("Công tắc Liên kết thiết bị"),
            detail: isEnabled
                ? "\(L10n.t("Đang lắng nghe cổng TCP "))\(listeningPort)"
                : L10n.t("Đang tắt — bật Liên kết thiết bị ở trên để mở kết nối."),
            passed: isEnabled && listeningPort > 0,
            warning: false
        ))

        let lanSummary = lanIfaces.map { "\($0.name): \(DeviceHubRustBridge.anonymizeIPv4($0.address))" }.joined(separator: ", ")
        steps.append(StepResult(
            title: L10n.t("Mạng Wi-Fi / Ethernet nội bộ"),
            detail: lanIfaces.isEmpty
                ? L10n.t("Không tìm thấy địa chỉ IPv4 trên Wi-Fi hoặc Ethernet.")
                : lanSummary,
            passed: !lanIfaces.isEmpty,
            warning: false
        ))

        steps.append(StepResult(
            title: L10n.t("Quảng bá Bonjour & UDP 47641"),
            detail: advertisingBonjour
                ? "\(L10n.t("Đang phát hiện "))\(nearbyCount)\(L10n.t(" thiết bị lân cận"))"
                : L10n.t("Chế độ mạng lạ đang ẩn tên máy — mở Thêm thiết bị để phát quảng bá tạm thời."),
            passed: advertisingBonjour,
            warning: !advertisingBonjour
        ))

        // Check `route -n get <peer_lan_ip>` for corporate VPN tunnel hijack
        let sampleTarget = peers.first(where: { !$0.lastHost.isEmpty })?.lastHost ?? "192.168.1.1"
        let routeIface = await lookupRouteInterface(for: sampleTarget)
        let hijacked = DeviceHubRustBridge.isCorporateVPNHijackingLAN(targetIP: sampleTarget, routeInterface: routeIface)
        steps.append(StepResult(
            title: L10n.t("Kiểm tra VPN doanh nghiệp chặn mạng nội bộ"),
            detail: hijacked
                ? "\(L10n.t("Hầm VPN ("))\(routeIface)\(L10n.t(") đang nuốt lưu lượng LAN — bật Local Network Sharing trong app VPN."))"
                : (vpnIfaces.isEmpty ? L10n.t("Không có hầm VPN can thiệp lưu lượng LAN.") : "\(L10n.t("Định tuyến LAN đi qua "))\(routeIface.isEmpty ? "en0" : routeIface)"),
            passed: !hijacked,
            warning: hijacked
        ))

        steps.append(StepResult(
            title: L10n.t("Cách ly thiết bị trên bộ phát Wi-Fi"),
            detail: L10n.t("Nếu điện thoại thấy tên máy nhưng kết nối báo hết giờ, Wi-Fi khách đang bật Client Isolation."),
            passed: true,
            warning: false
        ))

        var reportLines = [
            "XFinder DeviceHub Diagnostics",
            "enabled=\(isEnabled) tcp_port=\(listeningPort) bonjour=\(advertisingBonjour)",
            "lan_ifaces=\(lanSummary.isEmpty ? "none" : lanSummary)",
            "vpn_ifaces=\(vpnIfaces.map(\.name).joined(separator: ","))",
            "route_check_iface=\(routeIface) vpn_hijack=\(hijacked)",
            "paired_count=\(peers.count) nearby_count=\(nearbyCount)",
        ]
        for p in peers {
            reportLines.append("peer=\(DeviceHubRules.shortSuffix(p.id)) host=\(DeviceHubRustBridge.anonymizeIPv4(p.lastHost)):\(p.lastPort)")
        }
        return (steps, reportLines.joined(separator: "\n"))
    }

    private static func lookupRouteInterface(for ip: String) async -> String {
        await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/sbin/route")
            proc.arguments = ["-n", "get", ip]
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8) ?? ""
                for line in text.split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("interface:") {
                        return trimmed.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                    }
                }
            } catch {}
            return ""
        }.value
    }
}
