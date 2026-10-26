import CryptoKit
import Foundation
import Security

// 🤖 The synchronizable DEK item — issue #1089's DEK-sync slice: the backup
// blob's key ALSO stored as an iCloud-Keychain-synchronizable item, so a new
// device on the same Apple ID can open the vault after one Sign in with Apple
// sheet — no passkey ceremony, no credential manager in the loop.
//
// Three invariants, from the design (docs/accounts-and-recovery.md § Sign in
// with Apple, precisely):
//
// 1. **Two items, never a swap.** This is a SECOND item beside the existing
//    device-local session (HomeSessionStore, ThisDeviceOnly) — a distinct
//    service name, added by addition (add-or-update, never delete-then-add:
//    a crash between delete and add would lose the key). The device-local
//    item stays the source of truth on this device; the synced item is an
//    accelerator for the NEXT device, never a dependency — every failure
//    here falls back to the passkey path exactly as today.
// 2. **Write-gated on the anchor.** The item is only ever written once the
//    account holds a SiwA anchor — a synced DEK without the identity gate
//    would auto-unlock any device on the same Apple ID (the family-iPad
//    case). If the account definitively sheds its last SiwA anchor, the item
//    is cleared (account-wide via iCloud — correct: the gate is gone).
// 3. **Use-gated on a fresh assertion (job 1 gates job 2).** `release` is
//    the ONLY reader of the item, and its only callers run immediately after
//    a fresh SiwA verify — the Face ID moment on Apple's sheet. Release
//    additionally requires (a) the resolved account's anchor list to contain
//    the very anchor hash the item was written under, and (b) the DEK to
//    actually open that account's blob — cryptographic proof the key belongs
//    to the asserted identity's vault.
//
// The distinct service name is load-bearing beyond tidiness: AppReset's
// sign-out wipe deletes whole services by exact name, and deleting a
// synchronizable item removes it from EVERY device via iCloud — signing out
// of one Mac must not strip the account's travelling key from the member's
// other devices. Sign-out therefore leaves this item alone by construction;
// the use-gate is what keeps a signed-out device's lingering copy inert.
//
// Build-flag gated, OFF by default (the device matrix runs before it ships).
public enum DEKSync {
    // ---- the flag ------------------------------------------------------------

    static let flagKey = "dek_sync_enabled"

    /// OFF by default. Ships on by defining LCHAT_DEK_SYNC in Package.swift
    /// (the one-line flip once the device matrix passes). Until then Debug
    /// builds opt in per device: env LCHAT_DEK_SYNC=1 (a devicectl/scheme
    /// launch — latched into UserDefaults so later icon-tap launches keep it;
    /// =0 unlatches), or `defaults write <bundle id> dek_sync_enabled -bool
    /// YES` on the Mac. Resolved once per launch, like HomeBase.
    public static let enabled: Bool = resolveEnabled()

    private static func resolveEnabled() -> Bool {
        #if LCHAT_DEK_SYNC
        return true
        #elseif DEBUG
        let defaults = UserDefaults.standard
        switch ProcessInfo.processInfo.environment["LCHAT_DEK_SYNC"] {
        case "1": defaults.set(true, forKey: flagKey)
        case "0": defaults.removeObject(forKey: flagKey)
        default: break
        }
        return defaults.bool(forKey: flagKey)
        #else
        return false
        #endif
    }

    // ---- the item ------------------------------------------------------------

    /// What syncs: the DEK plus the SiwA anchor hash it was gated on (the
    /// opaque HMAC-peppered id GET /api/anchors hands the account's own
    /// client — reverses to nothing, and it's exactly what release must
    /// match). NEVER the link token: tokens are per-device transport auth;
    /// the releasing device mints its own via the fresh verify.
    struct Item: Codable, Equatable {
        var v: Int
        var dekB64: String       // base64url raw DEK bytes (32)
        var siwaAnchor: String   // the anchor id the write-gate saw
        var credentialID: String // which passkey wraps this DEK (informative)
    }

    // ---- the write-gate --------------------------------------------------------

    /// Add the synced item if this device's session holds the DEK and the
    /// account holds a SiwA anchor; clear it if the account definitively
    /// holds none. Every other outcome (signed out, anchor-only session,
    /// offline) changes nothing. Called from the session-adoption seam and
    /// once per launch — the launch call is how existing installs migrate by
    /// addition on their first unlock.
    public static func writeIfEligible(client: HomeClient = HomeClient()) async {
        guard enabled else { return }
        guard let session = HomeSessionStore.load(), session.dek != nil else { return }
        // 🤖 A DEK minted for a vault not written yet may still lose the race
        // to another device's vault — sync it once it's real (the launch call).
        guard session.fresh != true else { return }
        guard let anchors = try? await client.anchors(token: session.token) else { return }
        guard let siwa = anchors.first(where: { $0.kind == "siwa" }) else {
            clear() // the gate is gone — the key must not keep travelling
            return
        }
        save(Item(v: 1, dekB64: session.dekB64, siwaAnchor: siwa.id,
                  credentialID: session.credentialID))
    }

    // ---- the use-gate ----------------------------------------------------------

    /// Release the synced DEK against a FRESH SiwA session token — callers
    /// pass the token `siwaVerify` just returned, never a stored one. Returns
    /// the upgraded session plus the opened vault, or nil for any reason at
    /// all (flag off, no item, anchor mismatch, no blob, stale DEK) — nil
    /// always means "carry on exactly as before this feature existed".
    public static func release(token: String, client: HomeClient = HomeClient())
        async -> (session: HomeSession, contents: HomeVault.Contents)? {
        guard enabled, let item = load() else { return nil }
        guard let anchors = try? await client.anchors(token: token),
              releasable(item, anchors: anchors) else { return nil }
        guard let dekRaw = Data(base64urlEncoded: item.dekB64), dekRaw.count == 32 else { return nil }
        let dek = SymmetricKey(data: dekRaw)
        guard let fetch = try? await client.fetchBlob(token: token),
              let contents = try? HomeVault.open(fetch.bytes, dek: dek) else { return nil }
        return (HomeSession(token: token, credentialID: item.credentialID, dek: dek),
                contents)
    }

    /// The pure matching rule: the account the fresh assertion resolved must
    /// carry the very SiwA anchor the item was written under. A fresh
    /// account (unknown sub), someone else's account, or an account that
    /// since shed that anchor all fail here.
    static func releasable(_ item: Item, anchors: [HomeClient.AnchorEntry]) -> Bool {
        anchors.contains { $0.kind == "siwa" && $0.id == item.siwaAnchor }
    }

    // ---- the synchronizable keychain store -------------------------------------

    // Distinct service (see the header) + per-home-base account scoping, like
    // HomeSessionStore: a DEK minted against the dev home must never release
    // against production's.
    private static let service = "com.lchat.client.dek-synced"
    private static let accessGroup = "J5NDF5PCD8.com.elevenmessenger.messenger.shared"
    private static var account: String { "dek" + HomeBase.storageSuffix }

    /// Base attributes every call shares. kSecAttrSynchronizable must ride
    /// EVERY query — without it the keychain silently hides synchronizable
    /// items from matches and deletes.
    private static func attrs(withGroup: Bool) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if withGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    static func load() -> Item? {
        for withGroup in [true, false] {
            var query = attrs(withGroup: withGroup)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
               let data = out as? Data,
               let item = try? JSONDecoder().decode(Item.self, from: data) {
                return item
            }
        }
        return nil
    }

    /// Add-or-update in place — deliberately NOT Keychain.save's
    /// delete-then-add (a crash in that window loses the key everywhere).
    /// The shared group first so the Mac app can read what the iPhone wrote;
    /// ungrouped fallback for ad-hoc dev builds, matching Keychain.swift.
    @discardableResult
    static func save(_ item: Item) -> Bool {
        guard let data = try? JSONEncoder().encode(item) else { return false }
        for withGroup in [true, false] {
            var add = attrs(withGroup: withGroup)
            add[kSecValueData as String] = data
            // AfterFirstUnlock WITHOUT ThisDeviceOnly — the whole point is
            // that this item may leave the device (via iCloud Keychain only).
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            switch SecItemAdd(add as CFDictionary, nil) {
            case errSecSuccess:
                return true
            case errSecDuplicateItem:
                let update = [kSecValueData as String: data]
                if SecItemUpdate(attrs(withGroup: withGroup) as CFDictionary,
                                 update as CFDictionary) == errSecSuccess {
                    return true
                }
            default:
                break
            }
        }
        return false
    }

    /// Account-wide removal (iCloud propagates the delete) — only for when
    /// the gate itself is gone. Never called on sign-out.
    public static func clear() {
        for withGroup in [true, false] {
            SecItemDelete(attrs(withGroup: withGroup) as CFDictionary)
        }
    }
}
