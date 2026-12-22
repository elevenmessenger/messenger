import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// 🤖 This app's device key — the native half of the web's device-held key
// (home/web/static/devicekey.js; docs/accounts-and-recovery.md § The
// device-held key). The natives already keep the vault DEK itself in the
// keychain (HomeSession), so this key isn't how the app normally unlocks.
// It exists so the app is a FIRST-CLASS way into the vault, on the same
// footing as a browser:
//
// - the account is never keyless: a vault the app creates for a fresh
//   Apple/email/OIDC account carries this device's wrap in its header (the
//   web refuses to save a vault nothing can open, and so do we);
// - the web lists the app under "Your devices" (the label rides INSIDE the
//   encrypted object, `obj.devices[id] = {label, pub, added}`);
// - an identity sign-in on this device after its session was dropped (the
//   "Sign in a different way" escape) lands unlocked again, like a browser.
//
// Wire format — pinned by home/test/vault-keys.vectors.json, the same file
// the web and VaultKeysVectorTests read:
//
//     "device/<id>": base64url( ephPub(65) || iv(12) || AES-GCM(k, rawDEK) )
//     k = HKDF-SHA256(ECDH(eph, devicePub), salt "", info "lchat-thread-wrap")
//
// — ECIES.wrap, the messenger's thread-key wrap; nothing new. <id> is 16
// random bytes, base64url (22 chars).
//
// Storage: one record in the keychain beside the session (ThisDeviceOnly,
// wiped by AppReset on sign-out). The private half is a software P-256 key —
// the same exposure class as the DEK and the per-space user private keys
// already stored there, so it adds nothing a stolen unlocked device didn't
// already yield.
//
// The substitution defence, mirrored from the web: anyone who knows this
// device's public key could wrap a DEK of THEIR choosing to it. So the record
// keeps a short list of DEK check values recorded only when a DEK arrives
// legitimately (minted here, a passkey opened it, an approved hand-over
// delivered it, this device's own session held it); `unlock` refuses a wrap
// that opens to anything else.
public struct HomeDeviceKey: Codable, Equatable {
    public let id: String
    let privB64: String        // PKCS#8 DER, base64url — ECIES.unwrap's input
    public let pub: String     // raw uncompressed point, base64url
    public var label: String
    public let created: Double // epoch ms
    var checks: [String]

    // ---- the pure contract (mirrors devicekey.js; vector-tested) -------------

    public static let prefix = "device/"
    /// Device wraps per vault — at the cap a new one is refused, never an
    /// old one evicted (devicekey.js MAX_DEVICE_WRAPS).
    public static let maxWraps = 20
    /// DEK check values a device remembers (devicekey.js MAX_CHECKS).
    static let maxChecks = 4

    public enum EntryKind: String { case device, passkey, unknown }

    public static func validID(_ id: String) -> Bool {
        id.count == 22 && id.unicodeScalars.allSatisfy(isB64url)
    }

    /// Classify a keys-map name. Readers skip what they can't use; WRITERS
    /// ROUND-TRIP EVERY ENTRY THEY DON'T OWN.
    public static func kind(of name: String) -> EntryKind {
        guard !name.isEmpty else { return .unknown }
        if name.hasPrefix(prefix) { return validID(String(name.dropFirst(prefix.count))) ? .device : .unknown }
        return name.unicodeScalars.allSatisfy(isB64url) ? .passkey : .unknown
    }

    public static func deviceID(of name: String) -> String? {
        kind(of: name) == .device ? String(name.dropFirst(prefix.count)) : nil
    }

    public static func entryName(_ id: String) -> String { prefix + id }

    /// 🤖 Can anything other than a browser or app key open the vault: a
    /// phrase, a passkey that still exists, or a kind this build doesn't know?
    /// Another device's key may already be dead (Safari's 7-day storage purge,
    /// a wiped phone) without the vault knowing, so more devices aren't cover.
    /// `livePasskeys`: the account's passkey ids, nil = not known (count every
    /// one). Twin of hasWayInBeyondDevices (devicekey.js).
    static func hasWayInBeyondDevices(_ keys: [String: String], livePasskeys: Set<String>?) -> Bool {
        keys.keys.contains { name in
            switch kind(of: name) {
            case .device: return false
            case .passkey: return livePasskeys?.contains(name) ?? true
            case .unknown: return true
            }
        }
    }

    public static func deviceWrapCount(_ keys: [String: String]) -> Int {
        keys.keys.filter { kind(of: $0) == .device }.count
    }

    private static func isB64url(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: return true // 0-9 A-Z a-z - _
        default: return false
        }
    }

    /// The DEK's key check value: SHA-256("eleven-home-dek-check-v1" ‖ rawDEK),
    /// first 16 bytes, base64url. One-way; identifies a key, never unlocks one.
    public static func dekCheck(_ dek: SymmetricKey) -> String {
        var h = SHA256()
        h.update(data: Data("eleven-home-dek-check-v1".utf8))
        dek.withUnsafeBytes { h.update(bufferPointer: $0) }
        return Data(h.finalize()).prefix(16).base64urlEncodedString()
    }

    /// Newest first, deduplicated, capped.
    static func withCheck(_ checks: [String], _ check: String) -> [String] {
        Array(([check] + checks.filter { $0 != check }).prefix(maxChecks))
    }

    /// The name this app gives itself in "Your devices" and on the approver's
    /// screen — "Eleven on iPhone", parallel to the web's "Safari on Mac".
    public static func label(deviceNoun: String) -> String { "Eleven on " + deviceNoun }

    /// iPhone / iPad / Mac — the run target, never a user-assigned name.
    public static var deviceNoun: String {
        #if os(macOS)
        return "Mac"
        #elseif canImport(UIKit)
        if ProcessInfo.processInfo.isiOSAppOnMac { return "Mac" }
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        return "device"
        #endif
    }

    /// Add (or relabel) a device wrap — pure, over a raw vault object + keys
    /// map; everything else in both rides through untouched.
    public static func withDeviceWrap(obj: [String: Any], keys: [String: String], id: String,
                                      label: String, pub: String, added: Double, wrap: String)
        -> (obj: [String: Any], keys: [String: String]) {
        var obj = obj
        var keys = keys
        var devices = (obj["devices"] as? [String: Any]) ?? [:]
        devices[id] = ["label": label, "pub": pub, "added": added] as [String: Any]
        obj["devices"] = devices
        keys[entryName(id)] = wrap
        return (obj, keys)
    }

    /// Whether this device still needs adding (a wrap) or naming (a label).
    public static func needsWrap(obj: [String: Any], keys: [String: String], id: String) -> Bool {
        let named = ((obj["devices"] as? [String: Any])?[id]) != nil
        return keys[entryName(id)] == nil || !named
    }

    // ---- this device's record ----------------------------------------------------

    public var entryName: String { Self.entryName(id) }

    /// The DEK wrapped to this device (the vector's deviceWrap format).
    public func wrap(_ dek: SymmetricKey) throws -> String {
        try ECIES.wrap(rawKey: dek.withUnsafeBytes { Data($0) }, recipientPubB64: pub)
    }

    public func trusts(_ dek: SymmetricKey) -> Bool { checks.contains(Self.dekCheck(dek)) }

    /// This device's wrap from a keys map, opened — nil when there is none,
    /// it doesn't open, or it opens to a DEK this device never saw arrive
    /// legitimately (the substitution defence above).
    public func unlock(keys: [String: String]) -> SymmetricKey? {
        guard let wrapped = keys[entryName],
              let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: privB64) else { return nil }
        let dek = SymmetricKey(data: raw)
        return trusts(dek) ? dek : nil
    }

    // ---- the keychain (per home base, like HomeSessionStore) -----------------------

    static var account: String { "lchat.home.device" + HomeBase.storageSuffix }

    public static func load() -> HomeDeviceKey? {
        guard let rec = Keychain.load(HomeDeviceKey.self, account: account),
              validID(rec.id) else { return nil }
        return rec
    }

    /// This device's record, minted on first use. Nil only when the keychain
    /// won't keep it (an ad-hoc dev build without the entitlement) — a record
    /// we can't read back must never be wrapped to.
    public static func ensure() -> HomeDeviceKey? {
        if let have = load() { return have }
        let priv = P256.KeyAgreement.PrivateKey()
        var idBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, idBytes.count, &idBytes) == errSecSuccess else { return nil }
        let rec = HomeDeviceKey(id: Data(idBytes).base64urlEncodedString(),
                                privB64: priv.derRepresentation.base64urlEncodedString(),
                                pub: priv.publicKey.x963Representation.base64urlEncodedString(),
                                label: label(deviceNoun: deviceNoun),
                                created: Date().timeIntervalSince1970 * 1000,
                                checks: [])
        guard Keychain.save(rec, account: account) else { return nil }
        return load()
    }

    /// Record a DEK this device received legitimately. Best effort: the next
    /// legitimate arrival records it if this write is lost.
    public static func trust(_ dek: SymmetricKey) {
        guard var rec = ensure() else { return }
        let next = withCheck(rec.checks, dekCheck(dek))
        guard next != rec.checks else { return }
        rec.checks = next
        Keychain.save(rec, account: account)
    }

    /// 🤖 Delete this device's key — it was removed in "Your devices"
    /// (HomeRemoval). The next unlock here mints a new one, a new id.
    public static func forget() {
        Keychain.clear(account: account)
    }

    /// Test seam: a record built from known material (the vector's device).
    static func fixture(id: String, privPkcs8B64: String, pub: String, label: String,
                        checks: [String]) -> HomeDeviceKey {
        HomeDeviceKey(id: id, privB64: privPkcs8B64, pub: pub, label: label, created: 0, checks: checks)
    }
}
