import Foundation
import AppKit
import Network
import CoreImage
import CryptoKit

/// Central `@MainActor @Observable` coordinator for XFinder's `DeviceHub` (Ferret v1 clean-room subsystem).
///
/// Owns:
/// - Single source of truth for `"deviceHub.enabled"` (`defaultOn: false`), `"deviceHub.alwaysVisible"`, `"deviceHub.sharePairings"`
/// - 6-digit SAS Pairing + QR `ferret://pair?o=` (`CIFilter.qrCodeGenerator`) + Direct `IP:Port` + `Introduce` Mesh Trust
/// - Bidirectional Clipboard sync with echo suppression & 2-minute Offline Grace Slot
/// - Resumable SHA-256 verified File & Folder Drop (`~/Downloads/XFinder`) + Notch `DropTray` 3s Undo quick-send
/// - Standout Ferret features: `Find/Ring` (unmute + chime + restore volume), `Wake-on-LAN` (102B magic packet + relay),
///   `Handoff` safe-URI guard, `OTP` extractor (`Chép mã`), Incoming Call alerts, `Computer Actions` (10s countdown) &
///   Proximity Auto-Lock, and `ConnectionDoctor`.
@MainActor
@Observable
final class DeviceHubController {
    static let shared = DeviceHubController()

    static let enabledKey = DeviceHubRules.enabledKey
    static let alwaysVisibleKey = "deviceHub.alwaysVisible"
    static let sharePairingsKey = "deviceHub.sharePairings"

    // MARK: - Observable UI State

    struct ActivePairingPrompt: Identifiable, Equatable {
        let id = UUID()
        var sessionID: UUID
        var peerDeviceID: String
        var peerName: String
        var peerPublicKey: Data
        var sasSixDigits: String        // e.g. "482913"
        var isInitiator: Bool
        var localConfirmed: Bool = false
        var remoteConfirmed: Bool = false
        var alsoDevices: [String] = []
    }

    struct MeshIntroductionItem: Identifiable, Equatable {
        let id = UUID()
        var sponsorName: String
        var deviceID: String
        var deviceName: String
        var platform: UInt32
        var formFactor: UInt32
        var publicKey: Data
        var host: String
        var port: UInt16
        var inheritedACL: DeviceHubRules.FeatureACL
    }

    struct TransferProgressItem: Identifiable, Equatable {
        var id: String                  // transfer_id
        var peerName: String
        var isOutbound: Bool
        var title: String
        var bytesDone: UInt64
        var bytesTotal: UInt64
        var completedURL: URL?
        var errorText: String?

        var fraction: Double {
            guard bytesTotal > 0 else { return 0 }
            return min(1.0, max(0.0, Double(bytesDone) / Double(bytesTotal)))
        }
    }

    struct ActionCountdownBanner: Equatable {
        var title: String
        var peerName: String
        var remainingSeconds: Int
        var actionKind: UInt32
    }

    private(set) var isRunning = false
    private(set) var listeningPort: UInt16 = 0
    private(set) var localDeviceID = ""
    private(set) var pairedDevices: [DeviceKeychainStore.PairedDeviceRecord] = []
    private(set) var connectedPeerIDs: Set<String> = []
    private(set) var reconnectingPeerIDs: Set<String> = []
    private(set) var peerBatteryPercent: [String: Int] = [:]
    private(set) var nearbyDevices: [DiscoveredPeerCandidate] = []
    private(set) var activePairing: ActivePairingPrompt?
    private(set) var pendingIntroductions: [MeshIntroductionItem] = []
    private(set) var transfers: [TransferProgressItem] = []
    private(set) var currentPairURI: String?
    private(set) var currentPairQRImage: NSImage?
    private(set) var isRingingLocally = false
    private(set) var actionCountdown: ActionCountdownBanner?
    private(set) var lastStatusMessage: String?
    private(set) var lastCopiedOTP: String?
    private(set) var doctorSteps: [ConnectionDoctor.StepResult] = []
    private(set) var doctorReportText = ""

    // MARK: - Internal Runtime State

    private let store = DeviceKeychainStore.shared
    private let discovery = DeviceDiscoveryService()
    private var sessionsByID: [UUID: DeviceSession] = [:]
    private var trustedSessionByDeviceID: [String: DeviceSession] = [:]
    private var reconnectTasks: [String: Task<Void, Never>] = [:]
    private var activeOfferSecret: (secret: Data, expiresAtMs: UInt64)?
    private var pendingPairingNonces: [UUID: (reqNonce: Data?, ansNonce: Data?, commitment: Data?, reqEnvID: UInt64)] = [:]
    private var pendingOutboundOffers: [String: (urls: [URL], peerID: String)] = [:]
    private var inboundReceiveHandles: [String: (dir: URL, offer: FerretProto.TransferOffer, currentIndex: UInt32, handle: FileHandle?, finalURL: URL?, hasher: SHA256)] = [:]
    private var savedAudioBeforeRing: (volume: Double, muted: Bool)?
    private var ringTimer: Timer?
    private var ringTicks = 0
    private var countdownTimer: Timer?
    private var pingTimer: Timer?
    private var addingDeviceWindowOpen = false
    private var quickSendUndoTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var pendingQuickSendUndo: (id: UUID, peerName: String, fileCount: Int)?
    private var pausedMediaForIncomingCall = false
    private var localSendListener: NWListener?
    private struct LocalSendSessionState {
        var senderAlias: String
        var filesByID: [String: LocalSendInteropRules.PrepareFileEntry]
        var tokensByFileID: [String: String]
        var receivedFileIDs: Set<String>
        var lastURL: URL?
        var createdAt: Date
    }
    private var localSendSessions: [String: LocalSendSessionState] = [:]

    private init() {
        wireDiscoveryCallbacks()
        wireClipboardHook()
    }

    // MARK: - Settings & Lifecycle (`FeatureCatalog` contract)

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "deviceHub.enabled") as? Bool ?? false
    }

    var alwaysVisible: Bool {
        UserDefaults.standard.object(forKey: "deviceHub.alwaysVisible") as? Bool ?? false
    }

    var sharePairings: Bool {
        UserDefaults.standard.object(forKey: "deviceHub.sharePairings") as? Bool ?? true
    }

    var localSendEnabled: Bool {
        UserDefaults.standard.object(forKey: "deviceHub.localSendEnabled") as? Bool ?? true
    }

    var hasActiveTransfer: Bool {
        !inboundReceiveHandles.isEmpty || !pendingOutboundOffers.isEmpty || !localSendSessions.isEmpty
    }

    func confirmQuitIfTransferring() -> Bool {
        pruneExpiredLocalSendSessions()
        guard hasActiveTransfer else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("Đang truyền tệp qua Liên kết thiết bị")
        alert.informativeText = L10n.t("Thoát XFinder lúc này sẽ làm gián đoạn tệp đang gửi hoặc nhận.")
        alert.addButton(withTitle: L10n.t("Chờ truyền xong"))
        alert.addButton(withTitle: L10n.t("Dừng và thoát"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applySettings() {
        let id = store.ensureLoaded()
        localDeviceID = id.deviceID
        pairedDevices = store.peers
        if isEnabled {
            startIfNeeded()
            syncLocalSendReceiver()
        } else {
            shutdown(reason: 1) // GOODBYE_REASON_SHUTDOWN
        }
    }

    func startIfNeeded() {
        guard isEnabled else { return }
        let id = store.ensureLoaded()
        localDeviceID = id.deviceID
        pairedDevices = store.peers
        guard !isRunning else { return }

        let advertise = alwaysVisible || addingDeviceWindowOpen || pairedDevices.isEmpty
        discovery.start(
            deviceID: id.deviceID,
            deviceName: Self.localComputerName(),
            formFactor: Self.localFormFactor(),
            advertisePublicly: advertise
        )
        isRunning = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, self.isRunning else { return }
            self.listeningPort = self.discovery.listeningPort
            if advertise {
                self.discovery.broadcastAnnounce(
                    deviceID: id.deviceID,
                    deviceName: Self.localComputerName(),
                    formFactor: Self.localFormFactor(),
                    isReply: false
                )
            }
            self.dialKnownPeers()
        }
        startPingKeepalive()
        syncLocalSendReceiver()
    }

    func shutdownForQuit() {
        shutdown(reason: 1)
    }

    private func shutdown(reason: UInt32) {
        stopLocalRing(reason: 3)
        cancelActionCountdown()
        pingTimer?.invalidate()
        pingTimer = nil
        for (_, t) in reconnectTasks { t.cancel() }
        reconnectTasks.removeAll()
        reconnectingPeerIDs.removeAll()

        let openSessions = Array(sessionsByID.values)
        sessionsByID.removeAll()
        trustedSessionByDeviceID.removeAll()
        connectedPeerIDs.removeAll()
        for s in openSessions {
            s.sendGoodbyeAndClose(reason: reason)
        }
        discovery.stop()
        stopLocalSendReceiver()
        if pausedMediaForIncomingCall {
            pausedMediaForIncomingCall = false
        }
        listeningPort = 0
        isRunning = false
    }

    func setAddDeviceSheetOpen(_ open: Bool) {
        addingDeviceWindowOpen = open
        if open {
            refreshPairingOfferQR()
            if isEnabled {
                isRunning = false
                startIfNeeded()
            }
        } else {
            activeOfferSecret = nil
            currentPairURI = nil
            currentPairQRImage = nil
        }
    }

    // MARK: - Pairing: QR Offer (`ferret://pair?o=`), 6-Digit SAS, Direct IP:Port

    func refreshPairingOfferQR() {
        let id = store.ensureLoaded()
        let secret = DeviceHubRustBridge.csprngBytes(16)
        let expiresMs = UInt64((Date().timeIntervalSince1970 + 300) * 1000)
        activeOfferSecret = (secret, expiresMs)

        let hosts = DeviceDiscoveryService.localIPv4Interfaces()
            .filter { !$0.isVPN }
            .map(\.address)
        let port = discovery.listeningPort > 0 ? discovery.listeningPort : DeviceHubRules.defaultTCPPort
        guard let uri = DeviceHubRustBridge.makePairURI(
            deviceID: id.deviceID,
            name: Self.localComputerName(),
            hosts: hosts,
            port: port,
            publicKey32: id.publicKey32,
            secret16: secret,
            expiresAtMs: expiresMs
        ) else { return }
        currentPairURI = uri
        currentPairQRImage = Self.generateQRImage(from: uri)
    }

    func pairUsingOfferURI(_ rawURI: String) {
        guard isEnabled else {
            lastStatusMessage = L10n.t("Hãy bật Liên kết thiết bị trước khi ghép đôi.")
            return
        }
        startIfNeeded()
        guard let offer = DeviceHubRustBridge.parsePairURI(rawURI),
              let expectedPub = offer.staticPublicKey,
              let secret = offer.secret,
              let host = offer.hosts.first,
              offer.port > 0, offer.port <= 65535 else {
            lastStatusMessage = L10n.t("Liên kết ghép đôi không hợp lệ hoặc đã hết hạn.")
            return
        }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        if offer.expiresAtMs > 0 && nowMs > offer.expiresAtMs {
            lastStatusMessage = L10n.t("Mã ghép đôi đã hết hạn sau 5 phút — hãy tạo mã mới.")
            return
        }
        dialForOfferPairing(host: host, port: UInt16(offer.port), expectedPubKey: expectedPub, secret16: secret, peerNameHint: offer.name)
    }

    func pairWithCandidate(_ candidate: DiscoveredPeerCandidate) {
        dialForSASPairing(host: candidate.host, port: candidate.port)
    }

    func pairByDirectAddress(_ rawHostPort: String) {
        let trimmed = rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.hasPrefix("ferret://") {
            pairUsingOfferURI(trimmed)
            return
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1)
        let host = String(parts[0])
        let port = parts.count == 2 ? (UInt16(parts[1]) ?? DeviceHubRules.defaultTCPPort) : DeviceHubRules.defaultTCPPort
        dialForSASPairing(host: host, port: port)
    }

    func confirmActiveSASPairing(accepted: Bool) {
        guard var prompt = activePairing,
              let session = sessionsByID[prompt.sessionID] else {
            activePairing = nil
            return
        }
        if !accepted {
            if !prompt.isInitiator, let meta = pendingPairingNonces[prompt.sessionID] {
                let resp = FerretProto.PairingResponse(result: 2, device: localProtoDeviceInfo(), proof: Data())
                _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingResponse", payload: resp.encode(), replyTo: meta.reqEnvID)
            }
            activePairing = nil
            session.close()
            return
        }

        prompt.localConfirmed = true
        activePairing = prompt

        if prompt.isInitiator {
            var w = FerretProto.Writer()
            w.writeBool(1, true)
            _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingConfirm", payload: w.data)
        } else if prompt.remoteConfirmed {
            finalizeAnswererSASAcceptance(prompt: prompt, session: session)
        }
    }

    func resolveIntroduction(_ item: MeshIntroductionItem, accept: Bool) {
        pendingIntroductions.removeAll { $0.id == item.id }
        guard accept else { return }
        let record = DeviceKeychainStore.PairedDeviceRecord(
            id: item.deviceID,
            name: item.deviceName,
            platform: item.platform,
            formFactor: item.formFactor,
            staticPublicKey: item.publicKey,
            lastHost: item.host,
            lastPort: item.port > 0 ? item.port : DeviceHubRules.defaultTCPPort,
            vpnAddresses: [],
            macAddress: "",
            broadcastAddress: "",
            pairedAtMs: UInt64(Date().timeIntervalSince1970 * 1000),
            acl: item.inheritedACL
        )
        store.upsertPeer(record)
        pairedDevices = store.peers
        dialPeer(record)
    }

    func unpairDevice(_ deviceID: String) {
        reconnectTasks[deviceID]?.cancel()
        reconnectTasks.removeValue(forKey: deviceID)
        reconnectingPeerIDs.remove(deviceID)
        if let s = trustedSessionByDeviceID.removeValue(forKey: deviceID) {
            connectedPeerIDs.remove(deviceID)
            s.sendGoodbyeAndClose(reason: 2) // GOODBYE_REASON_UNPAIRED
        }
        store.removePeer(deviceID: deviceID)
        pairedDevices = store.peers
    }

    func updateACL(for deviceID: String, mutate: (inout DeviceHubRules.FeatureACL) -> Void) {
        store.updatePeerACL(deviceID: deviceID, mutate: mutate)
        pairedDevices = store.peers
        // Re-negotiate `Hello.features` immediately if currently connected
        if let s = trustedSessionByDeviceID[deviceID],
           let peer = pairedDevices.first(where: { $0.id == deviceID }) {
            let hello = FerretProto.Hello(
                device: localProtoDeviceInfo(),
                features: peer.acl.advertisedFeatures(),
                listenPort: UInt32(listeningPort > 0 ? listeningPort : DeviceHubRules.defaultTCPPort),
                vpnAddresses: [],
                wantsVpnAddresses: peer.acl.allowVPN
            )
            _ = s.sendEnvelope(feature: "session", type: "ferret.v1.Hello", payload: hello.encode())
        }
    }

    // MARK: - Standout Ferret Actions: Drop, Quick-Send Undo, Clipboard, Ring, Wake, Handoff, Doctor

    var onlineDropPeers: [DeviceKeychainStore.PairedDeviceRecord] {
        pairedDevices.filter { connectedPeerIDs.contains($0.id) && $0.acl.dropSend }
    }

    /// Schedules a 3-second cancellable quick-send from Notch `DropTray` so a mis-tap on a device chip is harmless.
    func scheduleTrayQuickSend(urls: [URL], to peer: DeviceKeychainStore.PairedDeviceRecord) {
        guard !urls.isEmpty else { return }
        cancelPendingQuickSend()
        let actionID = UUID()
        pendingQuickSendUndo = (actionID, peer.name, urls.count)
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.pendingQuickSendUndo?.id == actionID else { return }
            self.pendingQuickSendUndo = nil
            self.sendFiles(urls, toDeviceID: peer.id)
        }
        quickSendUndoTasks[actionID] = task
    }

    func cancelPendingQuickSend() {
        if let cur = pendingQuickSendUndo {
            quickSendUndoTasks[cur.id]?.cancel()
            quickSendUndoTasks.removeValue(forKey: cur.id)
            pendingQuickSendUndo = nil
        }
    }

    func sendFiles(_ urls: [URL], toDeviceID deviceID: String) {
        guard let session = trustedSessionByDeviceID[deviceID],
              let peer = pairedDevices.first(where: { $0.id == deviceID }),
              peer.acl.dropSend else {
            lastStatusMessage = L10n.t("Thiết bị hiện chưa kết nối hoặc đã tắt quyền gửi tệp.")
            return
        }

        // Expand directories into relative `folder` entries when needed
        var expandedURLs: [URL] = []
        var fileInfos: [FerretProto.FileInfo] = []
        var totalBytes: UInt64 = 0

        for rootURL in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let rootName = rootURL.lastPathComponent
                if let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) {
                    for case let childURL as URL in enumerator {
                        guard (try? childURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                        let relSub = childURL.deletingLastPathComponent().path.replacingOccurrences(of: rootURL.path, with: "")
                            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        let folderField = relSub.isEmpty ? rootName : "\(rootName)/\(relSub)"
                        let size = UInt64((try? childURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                        let mtime = Int64(((try? childURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0) * 1000)
                        expandedURLs.append(childURL)
                        fileInfos.append(FerretProto.FileInfo(name: childURL.lastPathComponent, size: size, folder: folderField, modifiedMs: mtime))
                        totalBytes += size
                    }
                }
            } else {
                let size = UInt64((try? FileManager.default.attributesOfItem(atPath: rootURL.path)[.size] as? NSNumber)?.uint64Value ?? 0)
                let mtime = Int64(((try? FileManager.default.attributesOfItem(atPath: rootURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                expandedURLs.append(rootURL)
                fileInfos.append(FerretProto.FileInfo(name: rootURL.lastPathComponent, size: size, folder: "", modifiedMs: mtime))
                totalBytes += size
            }
        }
        guard !fileInfos.isEmpty else { return }

        let transferID = UUID().uuidString.lowercased()
        pendingOutboundOffers[transferID] = (expandedURLs, deviceID)
        let title = fileInfos.count == 1 ? fileInfos[0].name : "\(fileInfos.count)\(L10n.t(" tệp"))"
        upsertTransfer(TransferProgressItem(
            id: transferID,
            peerName: peer.name,
            isOutbound: true,
            title: title,
            bytesDone: 0,
            bytesTotal: totalBytes,
            completedURL: nil,
            errorText: nil
        ))

        let offer = FerretProto.TransferOffer(transferId: transferID, files: fileInfos, text: "", chunkSize: 262_144)
        _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.TransferOffer", payload: offer.encode(), expectsReply: true)
    }

    func pushCurrentClipboard(toDeviceID deviceID: String) {
        let pb = NSPasteboard.general
        if let str = pb.string(forType: .string), !str.isEmpty {
            let bytes = Data(str.utf8)
            let kind: DeviceHubRules.ClipKind = str.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("http") ? .url : .text
            let clip = DeviceHubRules.OutboundClip(
                kind: kind,
                text: str,
                imageBytes: Data(),
                imageMime: "",
                contentHash: DeviceHubRules.clipContentHash(kind: kind, payload: bytes),
                createdAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            sendClip(clip, targetDeviceID: deviceID)
        }
    }

    func ringPeer(_ deviceID: String) {
        guard let session = trustedSessionByDeviceID[deviceID] else { return }
        var w = FerretProto.Writer()
        w.writeUInt32(1, 20)
        w.writeBool(2, true)
        _ = session.sendEnvelope(feature: "find", type: "ferret.find.v1.RingRequest", payload: w.data, expectsReply: true)
        lastStatusMessage = L10n.t("Đã gửi tín hiệu đổ chuông tìm thiết bị.")
    }

    func wakePeer(_ deviceID: String) {
        guard let peer = pairedDevices.first(where: { $0.id == deviceID }) else { return }
        if !peer.macAddress.isEmpty {
            _ = DeviceDiscoveryService.sendWakeOnLAN(
                macAddress: peer.macAddress,
                broadcastHost: peer.broadcastAddress,
                lastHost: peer.lastHost
            )
        }
        // Also ask any currently connected peer on the remote LAN to relay WakeRequest!
        for (otherID, session) in trustedSessionByDeviceID where otherID != deviceID {
            var w = FerretProto.Writer()
            w.writeString(1, deviceID)
            w.writeString(3, peer.lastHost)
            _ = session.sendEnvelope(feature: "wake", type: "ferret.wake.v1.WakeRequest", payload: w.data, expectsReply: true)
        }
        lastStatusMessage = L10n.t("Đã phát gói Magic Packet đánh thức thiết bị.")
    }

    func sendHandoffURL(_ urlString: String, toDeviceID deviceID: String) {
        guard DeviceHubRustBridge.isSafeHandoffURI(urlString),
              let session = trustedSessionByDeviceID[deviceID] else {
            lastStatusMessage = L10n.t("Chỉ hỗ trợ gửi liên kết an toàn (http, https, mailto, geo).")
            return
        }
        var act = FerretProto.Writer()
        act.writeString(1, UUID().uuidString)
        act.writeUInt32(2, 1) // ACTIVITY_KIND_WEB
        act.writeString(3, urlString)
        act.writeString(4, urlString)
        act.writeUInt64(11, UInt64(Date().timeIntervalSince1970 * 1000))
        act.writeString(13, localDeviceID)
        act.writeString(14, "XFinder")

        var req = FerretProto.Writer()
        req.writeMessage(1, act.data)
        _ = session.sendEnvelope(feature: "handoff", type: "ferret.handoff.v1.ContinueActivity", payload: req.data, expectsReply: true)
        lastStatusMessage = L10n.t("Đã chuyển liên kết sang thiết bị.")
    }

    func runConnectionDoctor() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await ConnectionDoctor.runDiagnostics(
                isEnabled: self.isEnabled,
                listeningPort: self.listeningPort,
                advertisingBonjour: self.discovery.isAdvertisingBonjour,
                peers: self.pairedDevices,
                nearbyCount: self.nearbyDevices.count
            )
            self.doctorSteps = result.steps
            self.doctorReportText = result.anonymizedReport
        }
    }

    func stopLocalRing(reason: UInt32 = 1) {
        guard isRingingLocally else { return }
        isRingingLocally = false
        ringTimer?.invalidate()
        ringTimer = nil
        if let saved = savedAudioBeforeRing {
            SystemControls.setVolume(saved.volume)
            SystemControls.setMuted(saved.muted)
            savedAudioBeforeRing = nil
        }
    }

    func cancelActionCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        actionCountdown = nil
    }

    func copyLastOTP() {
        guard let code = lastCopiedOTP, !code.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    // MARK: - Internal Session & Envelope Handling

    private func wireDiscoveryCallbacks() {
        discovery.onInboundConnection = { [weak self] conn, hostHint in
            guard let self, self.isEnabled else {
                conn.cancel()
                return
            }
            self.acceptInboundConnection(conn, hostHint: hostHint)
        }

        discovery.onDiscoveredCandidate = { [weak self] cand in
            guard let self, cand.id != self.localDeviceID else { return }
            self.recordNearbyCandidate(cand)
        }

        discovery.onReceivedAnnounce = { [weak self] ann, senderIP in
            guard let self, ann.deviceId != self.localDeviceID else { return }
            let port = ann.port > 0 && ann.port <= 65535 ? UInt16(ann.port) : DeviceHubRules.defaultTCPPort
            self.recordNearbyCandidate(DiscoveredPeerCandidate(
                id: ann.deviceId,
                name: ann.name,
                platform: ann.platform,
                formFactor: ann.formFactor,
                host: senderIP,
                port: port,
                lastSeen: Date()
            ))
            if !ann.reply && (self.alwaysVisible || self.addingDeviceWindowOpen || self.pairedDevices.contains(where: { $0.id == ann.deviceId })) {
                self.discovery.broadcastAnnounce(
                    deviceID: self.localDeviceID,
                    deviceName: Self.localComputerName(),
                    formFactor: Self.localFormFactor(),
                    isReply: true,
                    targetHost: senderIP
                )
            }
            if let idx = self.pairedDevices.firstIndex(where: { $0.id == ann.deviceId }) {
                self.store.updatePeerEndpoint(deviceID: ann.deviceId, host: senderIP, port: port)
                self.pairedDevices = self.store.peers
                if !self.connectedPeerIDs.contains(ann.deviceId) {
                    self.dialPeer(self.pairedDevices[idx])
                }
            }
        }
    }

    private func wireClipboardHook() {
        ClipboardManager.shared.onOutboundClip = { [weak self] clip in
            guard let self, self.isEnabled else { return }
            let targets = self.pairedDevices.filter { self.connectedPeerIDs.contains($0.id) && $0.acl.clipboardSend }
            if targets.isEmpty {
                ClipboardManager.shared.stashOfflineOutboundClip(clip)
            } else {
                for peer in targets {
                    self.sendClip(clip, targetDeviceID: peer.id)
                }
            }
        }
    }

    private func sendClip(_ clip: DeviceHubRules.OutboundClip, targetDeviceID: String) {
        guard let session = trustedSessionByDeviceID[targetDeviceID] else { return }
        let push = FerretProto.ClipPush(
            id: UUID().uuidString.lowercased(),
            kind: clip.kind.rawValue,
            text: clip.text,
            image: clip.imageBytes,
            imageMime: clip.imageMime,
            createdAtMs: clip.createdAtMs,
            sourceDeviceId: localDeviceID,
            sensitive: false,
            contentHash: clip.contentHash,
            expiresInMs: 0
        )
        _ = session.sendEnvelope(feature: "clipboard", type: "ferret.clipboard.v1.ClipPush", payload: push.encode())
    }

    private func recordNearbyCandidate(_ cand: DiscoveredPeerCandidate) {
        if pairedDevices.contains(where: { $0.id == cand.id }) { return }
        if let idx = nearbyDevices.firstIndex(where: { $0.id == cand.id }) {
            nearbyDevices[idx] = cand
        } else {
            nearbyDevices.append(cand)
        }
    }

    private func acceptInboundConnection(_ conn: NWConnection, hostHint: String) {
        let id = store.ensureLoaded()
        guard let session = DeviceSession(
            connection: conn,
            isInitiator: false,
            staticPrivateKey32: id.privateKey32,
            remoteHostHint: hostHint,
            remotePortHint: DeviceHubRules.defaultTCPPort
        ) else {
            conn.cancel()
            return
        }
        attachSession(session, mode: .normal)
        session.start()
    }

    private enum OutboundDialMode {
        case normal
        case sasPair
        case offerPair(expectedPub: Data, secret16: Data, nameHint: String)
    }

    private func dialKnownPeers() {
        for peer in pairedDevices where !connectedPeerIDs.contains(peer.id) && !peer.lastHost.isEmpty {
            dialPeer(peer)
        }
    }

    private func dialPeer(_ peer: DeviceKeychainStore.PairedDeviceRecord) {
        guard isEnabled, !peer.lastHost.isEmpty, trustedSessionByDeviceID[peer.id] == nil else { return }
        let port = peer.lastPort > 0 ? peer.lastPort : DeviceHubRules.defaultTCPPort
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(peer.lastHost), port: nwPort, using: .tcp)
        let id = store.ensureLoaded()
        guard let session = DeviceSession(
            connection: conn,
            isInitiator: true,
            staticPrivateKey32: id.privateKey32,
            remoteHostHint: peer.lastHost,
            remotePortHint: port
        ) else { return }
        attachSession(session, mode: .normal)
        session.start()
    }

    private func dialForSASPairing(host: String, port: UInt16) {
        guard isEnabled, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let id = store.ensureLoaded()
        guard let session = DeviceSession(
            connection: conn,
            isInitiator: true,
            staticPrivateKey32: id.privateKey32,
            remoteHostHint: host,
            remotePortHint: port
        ) else { return }
        attachSession(session, mode: .sasPair)
        session.start()
    }

    private func dialForOfferPairing(host: String, port: UInt16, expectedPubKey: Data, secret16: Data, peerNameHint: String) {
        guard isEnabled, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let id = store.ensureLoaded()
        guard let session = DeviceSession(
            connection: conn,
            isInitiator: true,
            staticPrivateKey32: id.privateKey32,
            remoteHostHint: host,
            remotePortHint: port
        ) else { return }
        attachSession(session, mode: .offerPair(expectedPub: expectedPubKey, secret16: secret16, nameHint: peerNameHint))
        session.start()
    }

    private func attachSession(_ session: DeviceSession, mode: OutboundDialMode) {
        sessionsByID[session.id] = session

        session.onHandshakeComplete = { [weak self] sess, remotePub, remoteDevID, hHash in
            guard let self else { return }
            self.handleHandshakeComplete(session: sess, remotePub: remotePub, remoteDevID: remoteDevID, handshakeHash: hHash, mode: mode)
        }

        session.onEnvelope = { [weak self] sess, env in
            guard let self else { return }
            self.handleEnvelope(session: sess, env: env, mode: mode)
        }

        session.onClosed = { [weak self] sess in
            guard let self else { return }
            self.sessionsByID.removeValue(forKey: sess.id)
            self.pendingPairingNonces.removeValue(forKey: sess.id)
            if let devID = sess.remoteDeviceID, self.trustedSessionByDeviceID[devID]?.id == sess.id {
                self.trustedSessionByDeviceID.removeValue(forKey: devID)
                self.connectedPeerIDs.remove(devID)
                if let peer = self.pairedDevices.first(where: { $0.id == devID }), self.isEnabled {
                    if peer.acl.proximityAutoLock {
                        Self.lockMacScreenNow()
                    }
                    self.scheduleReconnect(for: peer, attempt: 0)
                }
            }
        }
    }

    private func handleHandshakeComplete(
        session: DeviceSession,
        remotePub: Data,
        remoteDevID: String,
        handshakeHash: Data,
        mode: OutboundDialMode
    ) {
        // 1. Check if remote key is already paired & matches byte-for-byte
        if let existing = pairedDevices.first(where: { $0.id == remoteDevID && $0.staticPublicKey == remotePub }) {
            promoteToTrustedSession(session, peer: existing)
            return
        }

        // 2. Otherwise handle Initiator pairing modes
        switch mode {
        case .normal:
            // Inbound stranger waiting to send PairingRequest
            if session.isInitiator {
                session.close()
            }
        case .sasPair:
            let reqNonce = DeviceHubRustBridge.csprngBytes(16)
            let commit = DeviceHubRustBridge.sha256(reqNonce)
            pendingPairingNonces[session.id] = (reqNonce, nil, commit, 0)
            let req = FerretProto.PairingRequest(
                device: localProtoDeviceInfo(),
                proof: Data(),
                commitment: commit,
                alsoDevices: sharePairings ? pairedDevices.map(\.name) : []
            )
            _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingRequest", payload: req.encode(), expectsReply: true)
        case .offerPair(let expectedPub, let secret16, _):
            guard remotePub == expectedPub,
                  let proof = DeviceHubRustBridge.offerProof(secret16: secret16, handshakeHash32: handshakeHash, isResponse: false) else {
                lastStatusMessage = L10n.t("Khóa thiết bị không khớp với mã QR.")
                session.close()
                return
            }
            let req = FerretProto.PairingRequest(
                device: localProtoDeviceInfo(),
                proof: proof,
                commitment: Data(),
                alsoDevices: sharePairings ? pairedDevices.map(\.name) : []
            )
            _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingRequest", payload: req.encode(), expectsReply: true)
        }
    }

    private func promoteToTrustedSession(_ session: DeviceSession, peer: DeviceKeychainStore.PairedDeviceRecord) {
        if let dup = trustedSessionByDeviceID[peer.id], dup.id != session.id {
            dup.sendGoodbyeAndClose(reason: 3) // DUPLICATE
        }
        reconnectTasks[peer.id]?.cancel()
        reconnectTasks.removeValue(forKey: peer.id)
        reconnectingPeerIDs.remove(peer.id)

        session.markTrustedPeer()
        trustedSessionByDeviceID[peer.id] = session
        connectedPeerIDs.insert(peer.id)
        nearbyDevices.removeAll { $0.id == peer.id }

        let hello = FerretProto.Hello(
            device: localProtoDeviceInfo(),
            features: peer.acl.advertisedFeatures(),
            listenPort: UInt32(listeningPort > 0 ? listeningPort : DeviceHubRules.defaultTCPPort),
            vpnAddresses: [],
            wantsVpnAddresses: peer.acl.allowVPN
        )
        _ = session.sendEnvelope(feature: "session", type: "ferret.v1.Hello", payload: hello.encode())

        // Flush 2-minute Offline Grace Slot clipboard item if permitted!
        if peer.acl.clipboardSend, let graceClip = ClipboardManager.shared.popPendingOfflineClip() {
            sendClip(graceClip, targetDeviceID: peer.id)
        }
    }

    private func scheduleReconnect(for peer: DeviceKeychainStore.PairedDeviceRecord, attempt: Int) {
        guard isEnabled, !peer.lastHost.isEmpty else { return }
        reconnectingPeerIDs.insert(peer.id)
        let delay = DeviceHubRules.reconnectDelay(attempt: attempt)
        reconnectTasks[peer.id]?.cancel()
        reconnectTasks[peer.id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.isEnabled, !self.connectedPeerIDs.contains(peer.id) else { return }
            self.dialPeer(peer)
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled, self.isEnabled, !self.connectedPeerIDs.contains(peer.id) {
                self.scheduleReconnect(for: peer, attempt: attempt + 1)
            }
        }
    }

    private func handleEnvelope(session: DeviceSession, env: FerretProto.Envelope, mode: OutboundDialMode) {
        if !session.isTrustedPeer {
            handleStrangerPairingEnvelope(session: session, env: env, mode: mode)
            return
        }
        guard let devID = session.remoteDeviceID,
              let peer = pairedDevices.first(where: { $0.id == devID }),
              peer.acl.allowsInbound(feature: env.feature) else { return }

        switch (env.feature, env.type) {
        case ("session", "ferret.v1.Hello"):
            if let hello = FerretProto.Hello.decode(env.payload), hello.listenPort > 0, hello.listenPort <= 65535 {
                store.updatePeerEndpoint(deviceID: devID, host: session.remoteHostHint, port: UInt16(hello.listenPort))
                pairedDevices = store.peers
            }
        case ("session", "ferret.v1.Ping"):
            var r = FerretProto.Reader(env.payload)
            var sentAt: UInt64 = 0
            while let (f, wt) = r.readTag() {
                if f == 1 && wt == 0, let v = r.readVarint() { sentAt = v } else { _ = r.skip(wire: wt) }
            }
            var w = FerretProto.Writer()
            w.writeUInt64(1, sentAt)
            _ = session.sendEnvelope(feature: "session", type: "ferret.v1.Pong", payload: w.data, replyTo: env.id)
        case ("session", "ferret.v1.Pong"):
            var r = FerretProto.Reader(env.payload)
            while let (f, wt) = r.readTag() {
                if f == 1 && wt == 0, let sentAt = r.readVarint() {
                    let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                    if nowMs >= sentAt { session.updateRTT(Int(nowMs - sentAt)) }
                } else { _ = r.skip(wire: wt) }
            }
        case ("session", "ferret.v1.Presence"):
            var r = FerretProto.Reader(env.payload)
            while let (f, wt) = r.readTag() {
                if f == 3 && wt == 0, let raw = r.readVarint() {
                    let pct = Int(Int32(truncatingIfNeeded: raw))
                    if pct >= 0 && pct <= 100 { peerBatteryPercent[devID] = pct }
                } else { _ = r.skip(wire: wt) }
            }
        case ("session", "ferret.v1.Goodbye"):
            var reason: UInt32 = 0
            var r = FerretProto.Reader(env.payload)
            while let (f, wt) = r.readTag() {
                if f == 1 && wt == 0, let v = r.readVarint() { reason = UInt32(truncatingIfNeeded: v) } else { _ = r.skip(wire: wt) }
            }
            // Intentional shutdown/unpair must NOT trigger proximity auto-lock or reconnect storm!
            trustedSessionByDeviceID.removeValue(forKey: devID)
            connectedPeerIDs.remove(devID)
            if reason == 2 {
                store.removePeer(deviceID: devID)
                pairedDevices = store.peers
            }
            session.close()

        case ("clipboard", "ferret.clipboard.v1.ClipPush"):
            guard let push = FerretProto.ClipPush.decode(env.payload) else { return }
            let kind = DeviceHubRules.ClipKind(rawValue: push.kind) ?? .text
            ClipboardManager.shared.applyRemoteClip(DeviceHubRules.InboundClip(
                id: push.id,
                kind: kind,
                text: push.text,
                imageBytes: push.image,
                imageMime: push.imageMime,
                sourceDeviceID: devID,
                sourceDeviceName: peer.name,
                sensitive: push.sensitive,
                contentHash: push.contentHash
            ))

        case ("drop", "ferret.drop.v1.TransferOffer"):
            handleInboundTransferOffer(session: session, peer: peer, env: env)
        case ("drop", "ferret.drop.v1.TransferAnswer"):
            handleOutboundTransferAnswer(session: session, env: env)
        case ("drop", "ferret.drop.v1.Chunk"):
            handleInboundChunk(session: session, env: env)
        case ("drop", "ferret.drop.v1.FileComplete"):
            handleInboundFileComplete(session: session, peer: peer, env: env)
        case ("drop", "ferret.drop.v1.TransferComplete"):
            if let offer = FerretProto.TransferOffer.decode(env.payload) {
                inboundReceiveHandles.removeValue(forKey: offer.transferId)
            }

        case ("find", "ferret.find.v1.RingRequest"):
            triggerLocalFindRing(session: session, replyTo: env.id, peerName: peer.name)
        case ("find", "ferret.find.v1.StopRingRequest"):
            stopLocalRing(reason: 3)

        case ("handoff", "ferret.handoff.v1.ContinueActivity"),
             ("handoff", "ferret.handoff.v1.PublishActivity"):
            handleInboundHandoff(session: session, peer: peer, env: env)

        case ("notifications", "ferret.notifications.v1.NotificationPosted"):
            handleInboundNotification(peer: peer, payload: env.payload)

        case ("calls", "ferret.calls.v1.CallUpdate"):
            handleInboundCallUpdate(peer: peer, payload: env.payload)

        case ("actions", "ferret.actions.v1.RunAction"),
             ("remote_input", "ferret.remote_input.v1.LockRequest"):
            handleInboundComputerAction(session: session, peer: peer, env: env)

        default:
            break
        }
    }

    // MARK: - Stranger Pairing Handler (SAS + Offer QR)

    private func handleStrangerPairingEnvelope(session: DeviceSession, env: FerretProto.Envelope, mode: OutboundDialMode) {
        guard let remotePub = session.remotePublicKey,
              let remoteID = session.remoteDeviceID,
              let hHash = session.handshakeHash else {
            session.close()
            return
        }

        switch env.type {
        case "ferret.v1.PairingRequest":
            guard let req = FerretProto.PairingRequest.decode(env.payload),
                  req.device.id == remoteID else {
                session.close()
                return
            }
            // Path A: One-step QR / Offer proof
            if !req.proof.isEmpty {
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                guard let active = activeOfferSecret,
                      nowMs <= active.expiresAtMs,
                      DeviceHubRustBridge.verifyOfferProof(secret16: active.secret, handshakeHash32: hHash, isResponse: false, proof: req.proof),
                      let respProof = DeviceHubRustBridge.offerProof(secret16: active.secret, handshakeHash32: hHash, isResponse: true) else {
                    let bad = FerretProto.PairingResponse(result: 4, device: localProtoDeviceInfo(), proof: Data())
                    _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingResponse", payload: bad.encode(), replyTo: env.id)
                    session.close()
                    return
                }
                activeOfferSecret = nil // One-time consumption
                let okResp = FerretProto.PairingResponse(result: 1, device: localProtoDeviceInfo(), proof: respProof)
                _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingResponse", payload: okResp.encode(), replyTo: env.id)
                let saved = saveNewPeer(info: req.device, pubKey: remotePub, session: session)
                promoteToTrustedSession(session, peer: saved)
                return
            }

            // Path B: 6-digit SAS commitment -> challenge
            guard req.commitment.count == 32 else {
                session.close()
                return
            }
            let ansNonce = DeviceHubRustBridge.csprngBytes(16)
            pendingPairingNonces[session.id] = (nil, ansNonce, req.commitment, env.id)
            var cw = FerretProto.Writer()
            cw.writeBytes(1, ansNonce)
            _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingChallenge", payload: cw.data)
            activePairing = ActivePairingPrompt(
                sessionID: session.id,
                peerDeviceID: remoteID,
                peerName: req.device.name.isEmpty ? remoteID : req.device.name,
                peerPublicKey: remotePub,
                sasSixDigits: "------",
                isInitiator: false,
                alsoDevices: req.alsoDevices
            )

        case "ferret.v1.PairingChallenge":
            var r = FerretProto.Reader(env.payload)
            var ansNonce = Data()
            while let (f, wt) = r.readTag() {
                if f == 1 && wt == 2, let d = r.readData() { ansNonce = d } else { _ = r.skip(wire: wt) }
            }
            guard ansNonce.count == 16,
                  let meta = pendingPairingNonces[session.id],
                  let reqNonce = meta.reqNonce,
                  let code = DeviceHubRustBridge.sasSixDigits(handshakeHash: hHash, reqNonce: reqNonce, ansNonce: ansNonce) else {
                session.close()
                return
            }
            var rw = FerretProto.Writer()
            rw.writeBytes(1, reqNonce)
            _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingReveal", payload: rw.data)
            activePairing = ActivePairingPrompt(
                sessionID: session.id,
                peerDeviceID: remoteID,
                peerName: remoteID,
                peerPublicKey: remotePub,
                sasSixDigits: code,
                isInitiator: true
            )

        case "ferret.v1.PairingReveal":
            var r = FerretProto.Reader(env.payload)
            var reqNonce = Data()
            while let (f, wt) = r.readTag() {
                if f == 1 && wt == 2, let d = r.readData() { reqNonce = d } else { _ = r.skip(wire: wt) }
            }
            guard let meta = pendingPairingNonces[session.id],
                  let commit = meta.commitment,
                  let ansNonce = meta.ansNonce,
                  DeviceHubRustBridge.verifySASCommitment(revealedNonce: reqNonce, commitment: commit),
                  let code = DeviceHubRustBridge.sasSixDigits(handshakeHash: hHash, reqNonce: reqNonce, ansNonce: ansNonce),
                  var prompt = activePairing, prompt.sessionID == session.id else {
                session.close()
                return
            }
            prompt.sasSixDigits = code
            activePairing = prompt

        case "ferret.v1.PairingConfirm":
            var accepted = false
            var r = FerretProto.Reader(env.payload)
            while let (f, wt) = r.readTag() {
                if f == 1 && wt == 0, let v = r.readVarint() { accepted = (v != 0) } else { _ = r.skip(wire: wt) }
            }
            guard accepted, var prompt = activePairing, prompt.sessionID == session.id else {
                activePairing = nil
                session.close()
                return
            }
            prompt.remoteConfirmed = true
            activePairing = prompt
            if prompt.localConfirmed {
                finalizeAnswererSASAcceptance(prompt: prompt, session: session)
            }

        case "ferret.v1.PairingResponse":
            guard let resp = FerretProto.PairingResponse.decode(env.payload) else {
                session.close()
                return
            }
            guard resp.result == 1 else {
                activePairing = nil
                lastStatusMessage = L10n.t("Thiết bị kia đã từ chối ghép đôi.")
                session.close()
                return
            }
            if case .offerPair(_, let secret16, _) = mode {
                guard DeviceHubRustBridge.verifyOfferProof(secret16: secret16, handshakeHash32: hHash, isResponse: true, proof: resp.proof) else {
                    session.close()
                    return
                }
            }
            activePairing = nil
            let saved = saveNewPeer(info: resp.device, pubKey: remotePub, session: session)
            promoteToTrustedSession(session, peer: saved)

        default:
            session.close()
        }
    }

    private func finalizeAnswererSASAcceptance(prompt: ActivePairingPrompt, session: DeviceSession) {
        let reqEnvID = pendingPairingNonces[prompt.sessionID]?.reqEnvID ?? 0
        let resp = FerretProto.PairingResponse(result: 1, device: localProtoDeviceInfo(), proof: Data())
        _ = session.sendEnvelope(feature: "pairing", type: "ferret.v1.PairingResponse", payload: resp.encode(), replyTo: reqEnvID)
        activePairing = nil
        let info = FerretProto.DeviceInfo(id: prompt.peerDeviceID, name: prompt.peerName, platform: 0, formFactor: 1)
        let saved = saveNewPeer(info: info, pubKey: prompt.peerPublicKey, session: session)
        promoteToTrustedSession(session, peer: saved)
    }

    private func saveNewPeer(info: FerretProto.DeviceInfo, pubKey: Data, session: DeviceSession) -> DeviceKeychainStore.PairedDeviceRecord {
        let rec = DeviceKeychainStore.PairedDeviceRecord(
            id: info.id.isEmpty ? (session.remoteDeviceID ?? "") : info.id,
            name: info.name.isEmpty ? (session.remoteDeviceID ?? "Device") : info.name,
            platform: info.platform,
            formFactor: info.formFactor,
            staticPublicKey: pubKey,
            lastHost: session.remoteHostHint,
            lastPort: session.remotePortHint > 0 ? session.remotePortHint : DeviceHubRules.defaultTCPPort,
            vpnAddresses: [],
            macAddress: "",
            broadcastAddress: "",
            pairedAtMs: UInt64(Date().timeIntervalSince1970 * 1000),
            acl: DeviceHubRules.FeatureACL()
        )
        store.upsertPeer(rec)
        pairedDevices = store.peers
        lastStatusMessage = "\(L10n.t("Đã ghép đôi với "))\(rec.name)"
        return rec
    }

    // MARK: - Drop File Transfer Engine (`~/Downloads/XFinder`)

    private func handleInboundTransferOffer(session: DeviceSession, peer: DeviceKeychainStore.PairedDeviceRecord, env: FerretProto.Envelope) {
        guard let offer = FerretProto.TransferOffer.decode(env.payload), !offer.transferId.isEmpty else { return }
        let destRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/XFinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

        // Validate every path via Rust Bidi/traversal sanitizer first
        for f in offer.files {
            if DeviceHubRustBridge.sanitizeDropRelativePath(folder: f.folder, filename: f.name) == nil {
                let rej = FerretProto.TransferAnswer(transferId: offer.transferId, accepted: false, reason: 5) // INVALID
                _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.TransferAnswer", payload: rej.encode(), replyTo: env.id)
                return
            }
        }

        // Check purgeable-aware disk capacity
        let totalNeeded = offer.files.reduce(UInt64(0)) { $0 + $1.size }
        let freeBytes = UInt64((try? destRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? Int64.max)
        if totalNeeded + 67_108_864 > freeBytes {
            let rej = FerretProto.TransferAnswer(transferId: offer.transferId, accepted: false, reason: 3, fileIndex: 0, offset: max(1, freeBytes))
            _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.TransferAnswer", payload: rej.encode(), replyTo: env.id)
            return
        }

        if !offer.text.isEmpty && offer.files.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(offer.text, forType: .string)
            let ans = FerretProto.TransferAnswer(transferId: offer.transferId, accepted: true)
            _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.TransferAnswer", payload: ans.encode(), replyTo: env.id)
            return
        }

        inboundReceiveHandles[offer.transferId] = (destRoot, offer, 0, nil, nil, SHA256())
        let title = offer.files.count == 1 ? offer.files[0].name : "\(offer.files.count)\(L10n.t(" tệp"))"
        upsertTransfer(TransferProgressItem(
            id: offer.transferId,
            peerName: peer.name,
            isOutbound: false,
            title: title,
            bytesDone: 0,
            bytesTotal: totalNeeded,
            completedURL: nil,
            errorText: nil
        ))

        let ans = FerretProto.TransferAnswer(transferId: offer.transferId, accepted: true, reason: 0, fileIndex: 0, offset: 0)
        _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.TransferAnswer", payload: ans.encode(), replyTo: env.id)
    }

    private func handleInboundChunk(session: DeviceSession, env: FerretProto.Envelope) {
        guard let chunk = FerretProto.Chunk.decode(env.payload),
              var state = inboundReceiveHandles[chunk.transferId],
              Int(chunk.fileIndex) < state.offer.files.count else { return }

        let fileInfo = state.offer.files[Int(chunk.fileIndex)]
        if state.handle == nil || state.currentIndex != chunk.fileIndex {
            try? state.handle?.close()
            guard let cleanRel = DeviceHubRustBridge.sanitizeDropRelativePath(folder: fileInfo.folder, filename: fileInfo.name) else { return }
            let relURL = state.dir.appendingPathComponent(cleanRel)
            let parentDir = relURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let safeName = DeviceHubRules.uniqueFileName(relURL.lastPathComponent) { cand in
                FileManager.default.fileExists(atPath: parentDir.appendingPathComponent(cand).path)
            }
            let finalURL = parentDir.appendingPathComponent(safeName)
            FileManager.default.createFile(atPath: finalURL.path, contents: nil)
            state.handle = try? FileHandle(forWritingTo: finalURL)
            state.finalURL = finalURL
            state.currentIndex = chunk.fileIndex
            state.hasher = SHA256()
        }

        try? state.handle?.write(contentsOf: chunk.data)
        state.hasher.update(data: chunk.data)
        inboundReceiveHandles[chunk.transferId] = state

        if let idx = transfers.firstIndex(where: { $0.id == chunk.transferId }) {
            transfers[idx].bytesDone += UInt64(chunk.data.count)
        }

        if env.expectsReply {
            var ack = FerretProto.Writer()
            ack.writeString(1, chunk.transferId)
            ack.writeUInt32(2, chunk.fileIndex)
            ack.writeUInt64(3, chunk.offset + UInt64(chunk.data.count))
            _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.ChunkReceived", payload: ack.data, replyTo: env.id)
        }
    }

    private func handleInboundFileComplete(session: DeviceSession, peer: DeviceKeychainStore.PairedDeviceRecord, env: FerretProto.Envelope) {
        guard let fc = FerretProto.FileComplete.decode(env.payload),
              var state = inboundReceiveHandles[fc.transferId] else { return }
        try? state.handle?.close()
        state.handle = nil
        let actualDigest = Data(state.hasher.finalize())
        let ok = fc.sha256.isEmpty || actualDigest == fc.sha256
        if !ok, let badURL = state.finalURL {
            try? FileManager.default.removeItem(at: badURL)
        }
        let verified = FerretProto.FileVerified(transferId: fc.transferId, fileIndex: fc.fileIndex, ok: ok, reason: ok ? 0 : 2)
        _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.FileVerified", payload: verified.encode(), replyTo: env.id)

        if ok, Int(fc.fileIndex) + 1 >= state.offer.files.count {
            if let idx = transfers.firstIndex(where: { $0.id == fc.transferId }) {
                transfers[idx].bytesDone = transfers[idx].bytesTotal
                transfers[idx].completedURL = state.finalURL
            }
            NotchSurfaceController.shared.present(LiveActivity.Item(
                kind: .deviceHub,
                symbol: "arrow.down.doc.fill",
                titleKey: "Đã nhận tệp từ thiết bị",
                detail: peer.name,
                tint: .good,
                duration: 4,
                buttons: state.finalURL.map { [.revealFile($0)] } ?? []
            ))
            inboundReceiveHandles.removeValue(forKey: fc.transferId)
        } else {
            inboundReceiveHandles[fc.transferId] = state
        }
    }

    private func handleOutboundTransferAnswer(session: DeviceSession, env: FerretProto.Envelope) {
        guard let ans = FerretProto.TransferAnswer.decode(env.payload),
              let pending = pendingOutboundOffers[ans.transferId] else { return }
        guard ans.accepted else {
            if let idx = transfers.firstIndex(where: { $0.id == ans.transferId }) {
                transfers[idx].errorText = L10n.t("Thiết bị đích từ chối nhận tệp.")
            }
            pendingOutboundOffers.removeValue(forKey: ans.transferId)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.streamOutboundFiles(session: session, transferID: ans.transferId, urls: pending.urls, startFile: Int(ans.fileIndex), startOffset: ans.offset)
        }
    }

    private func streamOutboundFiles(session: DeviceSession, transferID: String, urls: [URL], startFile: Int, startOffset: UInt64) async {
        for idx in startFile..<urls.count {
            guard !session.isClosed else { return }
            let url = urls[idx]
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            var offset: UInt64 = (idx == startFile) ? startOffset : 0
            if offset > 0 { try? handle.seek(toOffset: offset) }
            var hasher = SHA256()

            while !session.isClosed {
                guard let data = try? handle.read(upToCount: 262_144), !data.isEmpty else { break }
                hasher.update(data: data)
                let chunk = FerretProto.Chunk(transferId: transferID, fileIndex: UInt32(idx), offset: offset, data: data)
                _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.Chunk", payload: chunk.encode())
                offset += UInt64(data.count)
                if let tIdx = transfers.firstIndex(where: { $0.id == transferID }) {
                    transfers[tIdx].bytesDone += UInt64(data.count)
                }
                await Task.yield()
            }
            try? handle.close()
            let digest = Data(hasher.finalize())
            let fc = FerretProto.FileComplete(transferId: transferID, fileIndex: UInt32(idx), sha256: digest)
            _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.FileComplete", payload: fc.encode(), expectsReply: true)
        }
        var doneW = FerretProto.Writer()
        doneW.writeString(1, transferID)
        _ = session.sendEnvelope(feature: "drop", type: "ferret.drop.v1.TransferComplete", payload: doneW.data)
        pendingOutboundOffers.removeValue(forKey: transferID)
    }

    private func upsertTransfer(_ item: TransferProgressItem) {
        if let idx = transfers.firstIndex(where: { $0.id == item.id }) {
            transfers[idx] = item
        } else {
            transfers.insert(item, at: 0)
            if transfers.count > 12 { transfers.removeLast(transfers.count - 12) }
        }
    }

    // MARK: - Find/Ring, Handoff, OTP & Notifications, Calls, Actions

    private func triggerLocalFindRing(session: DeviceSession, replyTo: UInt64, peerName: String) {
        if savedAudioBeforeRing == nil {
            savedAudioBeforeRing = (SystemControls.getVolume(), SystemControls.isMuted())
        }
        SystemControls.setMuted(false)
        if SystemControls.getVolume() < 0.75 {
            SystemControls.setVolume(0.85)
        }
        isRingingLocally = true
        _ = NSApp.requestUserAttention(.criticalRequest)
        NSSound.beep()

        ringTimer?.invalidate()
        ringTicks = 0
        ringTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRingingLocally else { return }
                self.ringTicks += 1
                NSSound(named: NSSound.Name("Glass"))?.play()
                if self.ringTicks >= 15 {
                    self.stopLocalRing(reason: 2)
                }
            }
        }

        var status = FerretProto.Writer()
        status.writeUInt32(1, 1) // RINGING
        status.writeUInt32(3, 18_000)
        _ = session.sendEnvelope(feature: "find", type: "ferret.find.v1.RingStatus", payload: status.data, replyTo: replyTo)

        NotchSurfaceController.shared.present(LiveActivity.Item(
            kind: .deviceHub,
            symbol: "bell.and.waves.left.and.right.fill",
            titleKey: "Đang đổ chuông tìm máy Mac",
            detail: peerName,
            tint: .warning,
            duration: 18,
            buttons: [.stopDeviceRing]
        ))
    }

    private func handleInboundHandoff(session: DeviceSession, peer: DeviceKeychainStore.PairedDeviceRecord, env: FerretProto.Envelope) {
        var r = FerretProto.Reader(env.payload)
        var uri = ""
        var title = ""
        while let (f, wt) = r.readTag() {
            if f == 1 && wt == 2, let actData = r.readData() {
                var ar = FerretProto.Reader(actData)
                while let (af, awt) = ar.readTag() {
                    switch (af, awt) {
                    case (3, 2): if let s = ar.readString() { title = s }
                    case (4, 2): if let s = ar.readString() { uri = s }
                    default: _ = ar.skip(wire: awt)
                    }
                }
            } else { _ = r.skip(wire: wt) }
        }
        guard DeviceHubRustBridge.isSafeHandoffURI(uri), let url = URL(string: uri) else { return }
        if env.type == "ferret.handoff.v1.ContinueActivity" {
            NSWorkspace.shared.open(url)
            var out = FerretProto.Writer()
            out.writeUInt32(1, 1) // OPENED
            _ = session.sendEnvelope(feature: "handoff", type: "ferret.handoff.v1.ContinueResult", payload: out.data, replyTo: env.id)
        } else {
            NotchSurfaceController.shared.present(LiveActivity.Item(
                kind: .deviceHub,
                symbol: "arrow.up.right.square.fill",
                titleKey: "Tiếp tục từ thiết bị",
                detail: title.isEmpty ? peer.name : title,
                tint: .neutral,
                duration: 8,
                buttons: [.join(url)]
            ))
        }
    }

    private func handleInboundNotification(peer: DeviceKeychainStore.PairedDeviceRecord, payload: Data) {
        var r = FerretProto.Reader(payload)
        var appName = ""
        var title = ""
        var body = ""
        var textHidden = false
        while let (f, wt) = r.readTag() {
            if f == 1 && wt == 2, let nData = r.readData() {
                var nr = FerretProto.Reader(nData)
                while let (nf, nwt) = nr.readTag() {
                    switch (nf, nwt) {
                    case (3, 2): if let s = nr.readString() { appName = s }
                    case (4, 2): if let s = nr.readString() { title = s }
                    case (5, 2): if let s = nr.readString() { body = s }
                    case (10, 0): if let v = nr.readVarint() { textHidden = (v != 0) }
                    default: _ = nr.skip(wire: nwt)
                    }
                }
            } else { _ = r.skip(wire: wt) }
        }

        if let otp = DeviceHubRustBridge.extractOTP(title: title, body: body) {
            lastCopiedOTP = otp
            NotchSurfaceController.shared.present(LiveActivity.Item(
                kind: .deviceHub,
                symbol: "key.fill",
                titleKey: "Mã xác thực từ điện thoại",
                detail: "\(peer.name) · \(otp)",
                tint: .good,
                duration: 12,
                buttons: [.copyOTP(otp)]
            ))
            return
        }

        let summary = textHidden ? peer.name : "\(appName.isEmpty ? peer.name : appName): \(title)"
        NotchSurfaceController.shared.present(LiveActivity.Item(
            kind: .deviceHub,
            symbol: "app.badge.fill",
            titleKey: textHidden ? "Thông báo có mã bảo mật trên điện thoại" : "Thông báo từ điện thoại",
            detail: summary,
            tint: .neutral,
            duration: 5
        ))
    }

    private func handleInboundCallUpdate(peer: DeviceKeychainStore.PairedDeviceRecord, payload: Data) {
        var r = FerretProto.Reader(payload)
        var callID = ""
        var caller = ""
        var state: UInt32 = 0
        while let (f, wt) = r.readTag() {
            if f == 1 && wt == 2, let cData = r.readData() {
                var cr = FerretProto.Reader(cData)
                var number = ""
                var name = ""
                while let (cf, cwt) = cr.readTag() {
                    switch (cf, cwt) {
                    case (1, 2): if let s = cr.readString() { callID = s }
                    case (2, 2): if let s = cr.readString() { number = s }
                    case (3, 2): if let s = cr.readString() { name = s }
                    case (6, 0): if let v = cr.readVarint() { state = UInt32(truncatingIfNeeded: v) }
                    default: _ = cr.skip(wire: cwt)
                    }
                }
                caller = name.isEmpty ? (number.isEmpty ? peer.name : number) : name
            } else { _ = r.skip(wire: wt) }
        }
        if state == 1 { // RINGING
            if NowPlayingMonitor.shared.liveSnapshot?.playing == true {
                _ = NowPlayingMonitor.shared.send(.pause)
                pausedMediaForIncomingCall = true
            }
            NotchSurfaceController.shared.present(LiveActivity.Item(
                kind: .deviceHub,
                symbol: "phone.down.waves.left.and.right",
                titleKey: "Cuộc gọi đến trên điện thoại",
                detail: caller,
                tint: .good,
                duration: 12,
                buttons: [.mutePhoneCall(peerID: peer.id, callID: callID)]
            ))
        } else if state == 0 || state == 3 || state == 4 {
            if pausedMediaForIncomingCall {
                pausedMediaForIncomingCall = false
                _ = NowPlayingMonitor.shared.send(.play)
            }
        }
    }

    func muteIncomingPhoneCall(peerID: String, callID: String) {
        guard let session = trustedSessionByDeviceID[peerID] else { return }
        var w = FerretProto.Writer()
        if !callID.isEmpty { w.writeString(1, callID) }
        w.writeUInt32(2, 3) // CALL_ACTION_SILENCE_RINGER
        _ = session.sendEnvelope(feature: "calls", type: "ferret.calls.v1.CallAction", payload: w.data)
    }

    private func handleInboundComputerAction(session: DeviceSession, peer: DeviceKeychainStore.PairedDeviceRecord, env: FerretProto.Envelope) {
        if env.type == "ferret.remote_input.v1.LockRequest" {
            Self.lockMacScreenNow()
            var w = FerretProto.Writer()
            w.writeUInt32(1, 1) // LOCKED
            _ = session.sendEnvelope(feature: "remote_input", type: "ferret.remote_input.v1.LockReply", payload: w.data, replyTo: env.id)
            return
        }

        var r = FerretProto.Reader(env.payload)
        var actionID = ""
        while let (f, wt) = r.readTag() {
            if f == 1 && wt == 2, let s = r.readString() { actionID = s } else { _ = r.skip(wire: wt) }
        }
        switch actionID {
        case "lock":
            Self.lockMacScreenNow()
        case "mute":
            SystemControls.setMuted(!SystemControls.isMuted())
        case "volume_up":
            SystemControls.setVolume(min(1.0, SystemControls.getVolume() + 0.1))
        case "volume_down":
            SystemControls.setVolume(max(0.0, SystemControls.getVolume() - 0.1))
        case "sleep":
            startCancellableCountdown(title: L10n.t("Đưa máy Mac vào chế độ ngủ"), peerName: peer.name, kind: 1)
        default:
            break
        }
        var reply = FerretProto.Writer()
        reply.writeUInt32(1, 1) // RUN_RESULT_DONE
        _ = session.sendEnvelope(feature: "actions", type: "ferret.actions.v1.RunActionReply", payload: reply.data, replyTo: env.id)
    }

    private func startCancellableCountdown(title: String, peerName: String, kind: UInt32) {
        cancelActionCountdown()
        actionCountdown = ActionCountdownBanner(title: title, peerName: peerName, remainingSeconds: 10, actionKind: kind)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, var banner = self.actionCountdown else { return }
                banner.remainingSeconds -= 1
                if banner.remainingSeconds <= 0 {
                    self.cancelActionCountdown()
                    if kind == 1 { Self.putMacToSleepNow() }
                } else {
                    self.actionCountdown = banner
                }
            }
        }
    }

    private func startPingKeepalive() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 25.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                var w = FerretProto.Writer()
                w.writeUInt64(1, nowMs)
                for (_, s) in self.trustedSessionByDeviceID {
                    _ = s.sendEnvelope(feature: "session", type: "ferret.v1.Ping", payload: w.data, expectsReply: true)
                }
            }
        }
    }

    // MARK: - Helpers

    private func localProtoDeviceInfo() -> FerretProto.DeviceInfo {
        FerretProto.DeviceInfo(
            id: localDeviceID,
            name: Self.localComputerName(),
            platform: 3,
            formFactor: Self.localFormFactor(),
            model: "Mac",
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.0",
            protocolVersion: 1,
            oldestProtocolVersion: 1
        )
    }

    private static func localComputerName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    private static func localFormFactor() -> UInt32 {
        // 3 = Laptop, 4 = Desktop
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        if size > 0 {
            var model = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.model", &model, &size, nil, 0) == 0 {
                let s = String(cString: model).lowercased()
                if s.contains("macbook") { return 3 }
            }
        }
        return 3
    }

    private static func generateQRImage(from text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 7, y: 7))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    private static func lockMacScreenNow() {
        typealias LockFn = @convention(c) () -> Void
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(handle, "SACLockScreenImmediate") {
            let fn = unsafeBitCast(sym, to: LockFn.self)
            fn()
        }
    }

    private static func putMacToSleepNow() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = ["sleepnow"]
        try? proc.run()
    }

    // MARK: - LocalSend v2.1 HTTP LAN Receiver (`53317/tcp`, Active Only When Enabled)

    private func syncLocalSendReceiver() {
        guard isEnabled && localSendEnabled else {
            stopLocalSendReceiver()
            return
        }
        guard localSendListener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: DeviceHubRules.localSendPort),
              let listener = try? NWListener(using: .tcp, on: port) else { return }
        listener.service = NWListener.Service(name: Self.localComputerName(), type: "_localsend._tcp")
        listener.newConnectionHandler = { [weak self] conn in
            Task { @MainActor [weak self] in
                self?.acceptLocalSendConnection(conn)
            }
        }
        listener.stateUpdateHandler = { [weak self] st in
            if case .failed = st {
                Task { @MainActor [weak self] in self?.stopLocalSendReceiver() }
            }
        }
        listener.start(queue: .global(qos: .userInitiated))
        localSendListener = listener
    }

    private func stopLocalSendReceiver() {
        localSendListener?.cancel()
        localSendListener = nil
        localSendSessions.removeAll()
    }

    private func pruneExpiredLocalSendSessions() {
        let now = Date()
        localSendSessions = localSendSessions.filter { now.timeIntervalSince($0.value.createdAt) < 600 }
    }

    private func acceptLocalSendConnection(_ conn: NWConnection) {
        let remoteHost: String = {
            if case .hostPort(let host, _) = conn.endpoint {
                return "\(host)"
            }
            return ""
        }()
        guard LocalSendInteropRules.isPrivateLANHost(remoteHost) else {
            conn.cancel()
            return
        }
        conn.start(queue: .global(qos: .userInitiated))
        readLocalSendHead(conn: conn, buffer: Data())
    }

    nonisolated private func readLocalSendHead(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] chunk, _, isComplete, err in
            guard let self else { conn.cancel(); return }
            if err != nil { conn.cancel(); return }
            var acc = buffer
            if let chunk, !chunk.isEmpty { acc.append(chunk) }
            if let head = LocalSendInteropRules.parseHTTPRequestHead(acc) {
                let initialBody = acc.count > head.bodyStartOffset
                    ? Data(acc[(acc.startIndex + head.bodyStartOffset)...])
                    : Data()
                Task { @MainActor [weak self] in
                    self?.routeLocalSendRequest(conn: conn, head: head, initialBody: initialBody)
                }
                return
            }
            if acc.count > LocalSendInteropRules.maxHeaderBytes || isComplete {
                conn.cancel()
                return
            }
            self.readLocalSendHead(conn: conn, buffer: acc)
        }
    }

    private func routeLocalSendRequest(
        conn: NWConnection,
        head: LocalSendInteropRules.ParsedHTTPHead,
        initialBody: Data
    ) {
        pruneExpiredLocalSendSessions()
        switch (head.method, head.path) {
        case ("GET", "/api/localsend/v2/info"), ("GET", "/api/localsend/v1/info"):
            let body = LocalSendInteropRules.buildInfoJSON(
                alias: Self.localComputerName(),
                deviceModel: "Mac",
                fingerprint: localDeviceID.isEmpty ? "xfinder" : localDeviceID,
                port: DeviceHubRules.localSendPort
            )
            Self.sendHTTPResponse(conn: conn, status: "200 OK", contentType: "application/json", body: body)

        case ("POST", "/api/localsend/v2/prepare-upload"):
            guard head.contentLength <= LocalSendInteropRules.maxJSONBodyBytes else {
                Self.sendHTTPResponse(conn: conn, status: "413 Payload Too Large")
                return
            }
            Self.collectSmallBody(conn: conn, initial: initialBody, expected: head.contentLength) { [weak self] fullBody in
                guard let self, let body = fullBody, let req = LocalSendInteropRules.parsePrepareUpload(body) else {
                    Self.sendHTTPResponse(conn: conn, status: "400 Bad Request")
                    return
                }
                Task { @MainActor [weak self] in
                    self?.handleLocalSendPrepareUpload(conn: conn, req: req)
                }
            }

        case ("POST", "/api/localsend/v2/upload"):
            guard let sid = head.query["sessionId"],
                  let fid = head.query["fileId"],
                  let tok = head.query["token"],
                  let state = localSendSessions[sid],
                  state.tokensByFileID[fid] == tok,
                  let entry = state.filesByID[fid] else {
                Self.sendHTTPResponse(conn: conn, status: "403 Forbidden")
                return
            }
            streamLocalSendUploadToDisk(
                conn: conn,
                sessionID: sid,
                entry: entry,
                contentLength: head.contentLength,
                initialBody: initialBody
            )

        case ("POST", "/api/localsend/v2/cancel"):
            if let sid = head.query["sessionId"] {
                localSendSessions.removeValue(forKey: sid)
            }
            Self.sendHTTPResponse(conn: conn, status: "200 OK")

        default:
            Self.sendHTTPResponse(conn: conn, status: "404 Not Found")
        }
    }

    private func handleLocalSendPrepareUpload(conn: NWConnection, req: LocalSendInteropRules.PrepareUploadRequest) {
        let destRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/XFinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

        for f in req.files {
            if DeviceHubRustBridge.sanitizeDropRelativePath(folder: "", filename: f.fileName) == nil {
                Self.sendHTTPResponse(conn: conn, status: "400 Bad Request")
                return
            }
        }

        // Single text-only message support (`fileType == "text/plain"` with inline `preview`)
        if req.files.count == 1, req.files[0].fileType == "text/plain", let text = req.files[0].preview, !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            Self.sendHTTPResponse(conn: conn, status: "204 No Content")
            return
        }

        let totalNeeded = req.files.reduce(UInt64(0)) { $0 + $1.size }
        let freeBytes = UInt64((try? destRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? Int64.max)
        guard LocalSendInteropRules.hasSufficientDiskSpace(requiredBytes: totalNeeded, availableBytes: freeBytes) else {
            Self.sendHTTPResponse(conn: conn, status: "507 Insufficient Storage")
            return
        }

        let sessionID = UUID().uuidString.lowercased()
        var filesByID: [String: LocalSendInteropRules.PrepareFileEntry] = [:]
        var tokensByFileID: [String: String] = [:]
        for f in req.files {
            filesByID[f.id] = f
            tokensByFileID[f.id] = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        localSendSessions[sessionID] = LocalSendSessionState(
            senderAlias: req.senderAlias,
            filesByID: filesByID,
            tokensByFileID: tokensByFileID,
            receivedFileIDs: [],
            lastURL: nil,
            createdAt: Date()
        )
        let title = req.files.count == 1 ? req.files[0].fileName : "\(req.files.count)\(L10n.t(" tệp"))"
        upsertTransfer(TransferProgressItem(
            id: sessionID,
            peerName: req.senderAlias,
            isOutbound: false,
            title: title,
            bytesDone: 0,
            bytesTotal: totalNeeded,
            completedURL: nil,
            errorText: nil
        ))
        let resp = LocalSendInteropRules.buildPrepareUploadResponse(sessionID: sessionID, tokensByFileID: tokensByFileID)
        Self.sendHTTPResponse(conn: conn, status: "200 OK", contentType: "application/json", body: resp)
    }

    private func streamLocalSendUploadToDisk(
        conn: NWConnection,
        sessionID: String,
        entry: LocalSendInteropRules.PrepareFileEntry,
        contentLength: Int,
        initialBody: Data
    ) {
        let destRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/XFinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        guard let cleanName = DeviceHubRustBridge.sanitizeDropRelativePath(folder: "", filename: entry.fileName) else {
            Self.sendHTTPResponse(conn: conn, status: "400 Bad Request")
            return
        }
        let safeName = DeviceHubRules.uniqueFileName((cleanName as NSString).lastPathComponent) { cand in
            FileManager.default.fileExists(atPath: destRoot.appendingPathComponent(cand).path)
        }
        let finalURL = destRoot.appendingPathComponent(safeName)
        FileManager.default.createFile(atPath: finalURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: finalURL) else {
            Self.sendHTTPResponse(conn: conn, status: "500 Internal Server Error")
            return
        }

        let targetBytes = contentLength > 0 ? contentLength : Int(min(entry.size, UInt64(Int.max)))
        var written = 0
        if !initialBody.isEmpty {
            let slice = initialBody.prefix(max(0, targetBytes))
            try? handle.write(contentsOf: slice)
            written += slice.count
            if let idx = transfers.firstIndex(where: { $0.id == sessionID }) {
                transfers[idx].bytesDone += UInt64(slice.count)
            }
        }
        if written >= targetBytes {
            try? handle.close()
            finishLocalSendFile(conn: conn, sessionID: sessionID, fileID: entry.id, savedURL: finalURL)
            return
        }
        Self.pumpUploadStream(conn: conn, handle: handle, remaining: targetBytes - written, onChunk: { [weak self] n in
            Task { @MainActor [weak self] in
                if let self, let idx = self.transfers.firstIndex(where: { $0.id == sessionID }) {
                    self.transfers[idx].bytesDone += UInt64(n)
                }
            }
        }, onDone: { [weak self] ok in
            try? handle.close()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if ok {
                    self.finishLocalSendFile(conn: conn, sessionID: sessionID, fileID: entry.id, savedURL: finalURL)
                } else {
                    try? FileManager.default.removeItem(at: finalURL)
                    conn.cancel()
                }
            }
        })
    }

    private func finishLocalSendFile(conn: NWConnection, sessionID: String, fileID: String, savedURL: URL) {
        Self.sendHTTPResponse(conn: conn, status: "200 OK")
        guard var st = localSendSessions[sessionID] else { return }
        st.receivedFileIDs.insert(fileID)
        st.lastURL = savedURL
        if st.receivedFileIDs.count >= st.filesByID.count {
            if let idx = transfers.firstIndex(where: { $0.id == sessionID }) {
                transfers[idx].bytesDone = transfers[idx].bytesTotal
                transfers[idx].completedURL = savedURL
            }
            NotchSurfaceController.shared.present(LiveActivity.Item(
                kind: .deviceHub,
                symbol: "arrow.down.doc.fill",
                titleKey: "Đã nhận tệp qua LocalSend",
                detail: st.senderAlias,
                tint: .good,
                duration: 4,
                buttons: [.revealFile(savedURL)]
            ))
            localSendSessions.removeValue(forKey: sessionID)
        } else {
            localSendSessions[sessionID] = st
        }
    }

    nonisolated private static func collectSmallBody(
        conn: NWConnection,
        initial: Data,
        expected: Int,
        completion: @escaping @Sendable (Data?) -> Void
    ) {
        if initial.count >= expected {
            completion(Data(initial.prefix(expected)))
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: max(1, expected - initial.count)) { chunk, _, isComplete, err in
            if err != nil { completion(nil); return }
            var acc = initial
            if let chunk, !chunk.isEmpty { acc.append(chunk) }
            if acc.count >= expected || isComplete {
                completion(acc.count >= expected ? Data(acc.prefix(expected)) : acc)
            } else {
                collectSmallBody(conn: conn, initial: acc, expected: expected, completion: completion)
            }
        }
    }

    nonisolated private static func pumpUploadStream(
        conn: NWConnection,
        handle: FileHandle,
        remaining: Int,
        onChunk: @escaping @Sendable (Int) -> Void,
        onDone: @escaping @Sendable (Bool) -> Void
    ) {
        if remaining <= 0 { onDone(true); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: min(262_144, remaining)) { chunk, _, isComplete, err in
            if err != nil { onDone(false); return }
            if let chunk, !chunk.isEmpty {
                do {
                    try handle.write(contentsOf: chunk)
                } catch {
                    onDone(false)
                    return
                }
                onChunk(chunk.count)
                let nextRem = remaining - chunk.count
                if nextRem <= 0 {
                    onDone(true)
                    return
                }
                if isComplete {
                    onDone(false)
                    return
                }
                pumpUploadStream(conn: conn, handle: handle, remaining: nextRem, onChunk: onChunk, onDone: onDone)
            } else if isComplete {
                onDone(remaining <= 0)
            } else {
                pumpUploadStream(conn: conn, handle: handle, remaining: remaining, onChunk: onChunk, onDone: onDone)
            }
        }
    }

    nonisolated private static func sendHTTPResponse(
        conn: NWConnection,
        status: String,
        contentType: String = "text/plain; charset=utf-8",
        body: Data = Data()
    ) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
