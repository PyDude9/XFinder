import Foundation
import Security
import IOKit

/// Manages the Mac's long-term X25519 identity in Login Keychain (`com.xfinder.ferret`, `ThisDeviceOnly`)
/// and persists paired devices (`peers.json`, `0600`) with Hardware UUID Migration Detection.
@MainActor
final class DeviceKeychainStore {
    static let shared = DeviceKeychainStore()

    private static let keychainService = "com.xfinder.ferret"
    private static let keychainAccountPrefix = "identity."

    struct LocalIdentity: Sendable {
        let privateKey32: Data
        let publicKey32: Data
        let deviceID: String
    }

    struct PairedDeviceRecord: Codable, Identifiable, Equatable, Sendable {
        var id: String                  // 16-char lowercase Base32
        var name: String
        var platform: UInt32            // 1=Android, 2=iOS, 3=macOS, 4=Linux, 5=Windows
        var formFactor: UInt32          // 1=Phone, 2=Tablet, 3=Laptop, 4=Desktop
        var staticPublicKey: Data       // 32 bytes
        var lastHost: String
        var lastPort: UInt16
        var vpnAddresses: [String]
        var macAddress: String          // optional "AA:BB:CC:DD:EE:FF" for Wake-on-LAN
        var broadcastAddress: String
        var pairedAtMs: UInt64
        var acl: DeviceHubRules.FeatureACL
    }

    private struct DiskVault: Codable {
        var version: Int = 1
        var deviceID: String
        var hardwareUUID: String
        var networkSalt: Data
        var trustedNetworkHashes: [String]
        var forgottenTimestamps: [String: UInt64]
        var peers: [PairedDeviceRecord]
    }

    private(set) var identity: LocalIdentity?
    private(set) var peers: [PairedDeviceRecord] = []
    private(set) var forgottenTimestamps: [String: UInt64] = [:]
    private(set) var trustedNetworkHashes: Set<String> = []
    private(set) var networkSalt = Data()
    /// Populated when app data was migrated to a new Mac (Keychain missing or `IOPlatformUUID` changed).
    private(set) var migratedFromPreviousMacDeviceNames: [String] = []

    private init() {}

    func ensureLoaded() -> LocalIdentity {
        if let identity { return identity }

        let dir = Self.vaultDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let vaultURL = dir.appendingPathComponent("peers.json")
        let hwUUID = Self.currentHardwareUUID()

        if let data = try? Data(contentsOf: vaultURL),
           let vault = try? JSONDecoder().decode(DiskVault.self, from: data) {
            let sameMac = (vault.hardwareUUID == hwUUID)
            if sameMac,
               let priv = Self.readKeychainPrivateKey(deviceID: vault.deviceID),
               let pub = DeviceHubRustBridge.x25519PublicKey(secretKey32: priv),
               let derivedID = DeviceHubRustBridge.deviceID(publicKey32: pub),
               derivedID == vault.deviceID {
                let id = LocalIdentity(privateKey32: priv, publicKey32: pub, deviceID: derivedID)
                self.identity = id
                self.peers = vault.peers
                self.forgottenTimestamps = vault.forgottenTimestamps
                self.trustedNetworkHashes = Set(vault.trustedNetworkHashes)
                self.networkSalt = vault.networkSalt.count == 16 ? vault.networkSalt : DeviceHubRustBridge.csprngBytes(16)
                return id
            } else {
                // Migration detected: never impersonate the old Mac; generate fresh identity and remember names to re-pair.
                migratedFromPreviousMacDeviceNames = vault.peers.map(\.name)
            }
        }

        let freshPriv = DeviceHubRustBridge.csprngBytes(32)
        let freshPub = DeviceHubRustBridge.x25519PublicKey(secretKey32: freshPriv) ?? Data(repeating: 0, count: 32)
        let freshID = DeviceHubRustBridge.deviceID(publicKey32: freshPub) ?? DeviceHubRules.deriveDeviceID(fromPublicKey: freshPub)
        Self.writeKeychainPrivateKey(freshPriv, deviceID: freshID)

        let id = LocalIdentity(privateKey32: freshPriv, publicKey32: freshPub, deviceID: freshID)
        self.identity = id
        self.networkSalt = DeviceHubRustBridge.csprngBytes(16)
        saveVault()
        return id
    }

    func upsertPeer(_ record: PairedDeviceRecord) {
        _ = ensureLoaded()
        forgottenTimestamps.removeValue(forKey: record.id)
        if let idx = peers.firstIndex(where: { $0.id == record.id }) {
            peers[idx] = record
        } else {
            peers.append(record)
        }
        saveVault()
    }

    func updatePeerACL(deviceID: String, mutate: (inout DeviceHubRules.FeatureACL) -> Void) {
        guard let idx = peers.firstIndex(where: { $0.id == deviceID }) else { return }
        mutate(&peers[idx].acl)
        saveVault()
    }

    func updatePeerEndpoint(deviceID: String, host: String, port: UInt16) {
        guard let idx = peers.firstIndex(where: { $0.id == deviceID }), !host.isEmpty, port > 0 else { return }
        if peers[idx].lastHost != host || peers[idx].lastPort != port {
            peers[idx].lastHost = host
            peers[idx].lastPort = port
            saveVault()
        }
    }

    func updatePeerWakeInfo(deviceID: String, macAddress: String, broadcast: String) {
        guard let idx = peers.firstIndex(where: { $0.id == deviceID }), !macAddress.isEmpty else { return }
        peers[idx].macAddress = macAddress
        if !broadcast.isEmpty { peers[idx].broadcastAddress = broadcast }
        saveVault()
    }

    func removePeer(deviceID: String) {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        peers.removeAll { $0.id == deviceID }
        forgottenTimestamps[deviceID] = nowMs
        saveVault()
    }

    func dismissMigrationBanner() {
        migratedFromPreviousMacDeviceNames = []
    }

    func markNetworkTrusted(fingerprintHex: String) {
        guard !fingerprintHex.isEmpty else { return }
        if trustedNetworkHashes.insert(fingerprintHex).inserted {
            saveVault()
        }
    }

    func isNetworkTrusted(fingerprintHex: String) -> Bool {
        guard !fingerprintHex.isEmpty else { return false }
        return trustedNetworkHashes.contains(fingerprintHex)
    }

    private func saveVault() {
        guard let identity else { return }
        let dir = Self.vaultDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let vault = DiskVault(
            deviceID: identity.deviceID,
            hardwareUUID: Self.currentHardwareUUID(),
            networkSalt: networkSalt,
            trustedNetworkHashes: Array(trustedNetworkHashes).sorted(),
            forgottenTimestamps: forgottenTimestamps,
            peers: peers
        )
        guard let encoded = try? JSONEncoder().encode(vault) else { return }
        let url = dir.appendingPathComponent("peers.json")
        let tmp = dir.appendingPathComponent("peers.json.tmp")
        try? encoded.write(to: tmp, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func vaultDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("XFinder/DeviceHub", isDirectory: true)
    }

    // MARK: - Keychain (`ThisDeviceOnly` — never synced via iCloud Keychain)

    private static func readKeychainPrivateKey(deviceID: String) -> Data? {
        let account = keychainAccountPrefix + deviceID
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            // Fallback local file if ad-hoc signature cannot read previous Keychain item
            let fallback = vaultDirectory().appendingPathComponent("identity.key")
            if let raw = try? Data(contentsOf: fallback), raw.count == 32 { return raw }
            return nil
        }
        return data
    }

    private static func writeKeychainPrivateKey(_ key32: Data, deviceID: String) {
        let account = keychainAccountPrefix + deviceID
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key32,
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status != errSecSuccess {
            // Ensure ad-hoc signed dev builds never lose their identity across launches
            let fallback = vaultDirectory().appendingPathComponent("identity.key")
            try? key32.write(to: fallback, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallback.path)
        }
    }

    static func currentHardwareUUID() -> String {
        let expert = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard expert != 0 else { return "unknown-mac" }
        defer { IOObjectRelease(expert) }
        if let cf = IORegistryEntryCreateCFProperty(expert, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
            return cf
        }
        return "unknown-mac"
    }
}
