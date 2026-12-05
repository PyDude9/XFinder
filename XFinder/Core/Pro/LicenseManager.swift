import Foundation
import Observation
import Security

/// XF-T29 — the app's tier, the 14-day trial and the licence key. The ONE reader of `pro.trialStart`, `pro.maxSeenDate`
/// and `pro.simulateTier`; every gate asks `allows`/`limit` here.
///
/// Owner 2026-10-24: "build ở đây thì cứ build full; sau khi final release mới free/pro" — a development (DEBUG) build is
/// never limited, unless `pro.simulateTier` is set to try the gates ("free" | "trial" | "pro").
@MainActor
@Observable
final class LicenseManager {
    static let shared = LicenseManager()

    private(set) var tier: ProTier = .pro
    private(set) var licensee: String?

    private init() { refresh() }

    /// True on DEBUG builds, pre-launch builds (`publicKeyRaw == nil`), and local Release `-O` builds signed with
    /// `"XFinder Dev"` / `"Apple Development"` rather than a customer distribution certificate.
    nonisolated static let isOwnerBuild: Bool = {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        return Entitlement.isOwnerBuild(
            isDebugBuild: debug,
            publicKeyConfigured: LicenseKey.publicKeyRaw != nil,
            isDistributionSigned: isSignedForDistribution()
        )
    }()

    /// Checks whether the running Mach-O carries an official customer distribution certificate.
    private nonisolated static func isSignedForDistribution() -> Bool {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else {
            return false
        }
        var commonName: CFString?
        guard SecCertificateCopyCommonName(leaf, &commonName) == errSecSuccess,
              let cn = commonName as String? else {
            return false
        }
        return cn.hasPrefix("Developer ID Application:")
            || cn.hasPrefix("Apple Distribution:")
            || cn.hasPrefix("3rd Party Mac Developer Application:")
    }

    /// The ONE reader of `pro.simulateTier` (active on owner builds only; "" = not simulating).
    private static var simulatedTier: String {
        guard isOwnerBuild else { return "" }
        return UserDefaults.standard.string(forKey: "pro.simulateTier") ?? ""
    }

    /// Limits apply in a customer distribution build, or in an owner build that explicitly simulates a tier.
    var isEnforced: Bool {
        Entitlement.shouldEnforce(isOwnerBuild: Self.isOwnerBuild, simulatedTier: Self.simulatedTier)
    }

    func allows(_ feature: ProFeature) -> Bool { Entitlement.allows(feature, tier: tier) }
    func limit(_ limit: ProLimit) -> Int? { Entitlement.limit(limit, tier: tier) }

    /// Launch and didBecomeActive: starts the trial on the first launch, remembers the latest time seen (a clock set back
    /// does not extend the trial), re-reads the licence.
    func refresh() {
        let d = UserDefaults.standard
        let now = Date()
        // The ONE reader of `pro.trialStart` (seconds since 1970; 0 = no trial yet).
        var trialStart = d.object(forKey: "pro.trialStart") as? Double ?? 0
        if trialStart == 0 {
            trialStart = now.timeIntervalSince1970
            d.set(trialStart, forKey: "pro.trialStart")
        }
        // The ONE reader of `pro.maxSeenDate` (seconds since 1970; 0 = never).
        let maxSeen = max(d.object(forKey: "pro.maxSeenDate") as? Double ?? 0, now.timeIntervalSince1970)
        d.set(maxSeen, forKey: "pro.maxSeenDate")

        let payload = Self.storedKey().flatMap { key in LicenseKey.publicKeyRaw.flatMap { LicenseKey.verify(key, publicKey: $0) } }
        licensee = payload?.licensee

        switch Self.simulatedTier {
        case "free": tier = .free
        case "trial":
            tier = Entitlement.tier(enforced: true, licenseValid: false, trialStart: Date(timeIntervalSince1970: trialStart),
                                    now: now, maxSeen: Date(timeIntervalSince1970: maxSeen))
        case "pro": tier = .pro
        default:
            tier = Entitlement.tier(enforced: isEnforced, licenseValid: payload != nil,
                                    trialStart: Date(timeIntervalSince1970: trialStart), now: now,
                                    maxSeen: Date(timeIntervalSince1970: maxSeen))
        }
    }

    /// Checks the signature offline; a valid key is kept in the app's own Keychain item.
    @discardableResult
    func activate(_ key: String) -> Bool {
        guard let pub = LicenseKey.publicKeyRaw, LicenseKey.verify(key, publicKey: pub) != nil else { return false }
        Self.storeKey(key.filter { !$0.isWhitespace })
        refresh()
        return true
    }

    func deactivate() {
        Self.deleteKey()
        refresh()
    }

    // MARK: Keychain — the app's own generic-password item, never anyone else's

    private static let service = "com.xfinder.app.license"
    private static let account = "XFinder Pro"

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func storedKey() -> String? {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func storeKey(_ key: String) {
        deleteKey()
        var q = query()
        q[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    private static func deleteKey() {
        SecItemDelete(query() as CFDictionary)
    }
}
