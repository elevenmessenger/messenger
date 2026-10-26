import CryptoKit
import Foundation

// 🤖 The vault edits that involve this device's own key (HomeDeviceKey): a
// fresh account's first vault, the anchor landing, adding this device's
// wrap at unlock moments, and retiring it at sign-out. The native half of
// the web's device-held key (home/web/static/home.js startFreshVault /
// ensureDeviceWrap / removeKeyEntry; docs/accounts-and-recovery.md § The
// device-held key). Rules carried over unchanged:
//
// - a vault is never written with no way in (HomeCrypto refuses an empty
//   keys map; retiring never removes the last entry);
// - this device only ever wraps a DEK it holds legitimately, and only to ITS
//   OWN public key — never to anything the server supplied;
// - every keys-map entry and object field it doesn't own rides through;
// - its wrap is added at unlock moments, not on every save, so a removal made
//   on the web ("Your devices") sticks until this device next unlocks.
extension HomeSync {
    enum FirstWrite { case landed, raced, failed }

    /// The account's first vault: the device's spaces, sealed under the DEK
    /// minted at sign-in, with this device's wrap + label as its one way in.
    /// If-Match "0" — a vault someone else wrote meanwhile is never clobbered.
    static func createFirstVault(instances: [SavedInstance], session: HomeSession,
                                 dek: SymmetricKey, client: HomeClient) async -> FirstWrite {
        guard let device = HomeDeviceKey.ensure(),
              let sealed = try? firstVault(instances: instances, dek: dek, device: device, now: nowMS)
        else { return .failed }
        do {
            return try await client.putBlob(token: session.token, bytes: sealed, ifMatch: "0") == nil
                ? .raced : .landed
        } catch {
            return .failed
        }
    }

    /// The fresh DEK's vault now exists: an ordinary session from here on.
    /// Only touches the stored session if it's still the one we were given.
    static func markWritten(_ session: HomeSession) {
        guard var cur = HomeSessionStore.load(), cur.dekB64 == session.dekB64, cur.fresh == true else { return }
        cur.fresh = nil
        HomeSessionStore.save(cur)
    }

    /// Another device created the account's vault first, under its own DEK:
    /// ours opens nothing, so drop it and land sealed (the token stays — the
    /// unlock is approve-from-a-device, or a passkey). Spaces joined here stay
    /// on this device and push once unlocked, as for any sealed session.
    static func demote(_ session: HomeSession) {
        guard let cur = HomeSessionStore.load(), cur.dekB64 == session.dekB64, cur.fresh == true else { return }
        HomeSessionStore.save(HomeSession(token: cur.token))
    }

    private static var nowMS: Double { Date().timeIntervalSince1970 * 1000 }

    // ---- the pure envelope edits (unit-tested against the shared vectors) ------------

    /// The first vault's envelope: the device's spaces (patched exactly as a
    /// push patches them), sealed under `dek`, with `device`'s wrap + label as
    /// its only way in.
    static func firstVault(instances: [SavedInstance], dek: SymmetricKey, device: HomeDeviceKey,
                           now: Double) throws -> Data {
        let base = patchedVault(["v": 1, "servers": [[String: Any]]()], instances: instances)
        let next = HomeDeviceKey.withDeviceWrap(obj: base, keys: [:], id: device.id, label: device.label,
                                                pub: device.pub, added: now, wrap: try device.wrap(dek))
        return try HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek)
    }

    enum DeviceWrapEdit: Equatable {
        case unchanged           // already wrapped and named
        case atCap               // MAX device wraps already — refuse, never evict
        case sealed(Data)        // the envelope to write
    }

    /// `envelope` with `device`'s wrap and label added (a missing label alone
    /// is just added — the wrap there is kept). Every other keys-map entry and
    /// object field rides through. Throws when `dek` doesn't open it.
    static func addingDeviceWrap(_ envelope: Data, dek: SymmetricKey, device: HomeDeviceKey,
                                 now: Double) throws -> DeviceWrapEdit {
        let obj = try HomeVault.openRawObject(envelope, dek: dek)
        let keys = try HomeCrypto.unpack(envelope).keys
        guard HomeDeviceKey.needsWrap(obj: obj, keys: keys, id: device.id) else { return .unchanged }
        let have = keys[device.entryName]
        guard have != nil || HomeDeviceKey.deviceWrapCount(keys) < HomeDeviceKey.maxWraps else { return .atCap }
        let next = HomeDeviceKey.withDeviceWrap(obj: obj, keys: keys, id: device.id, label: device.label,
                                                pub: device.pub, added: now, wrap: try have ?? device.wrap(dek))
        return .sealed(try HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek))
    }

    // ---- the anchor landing ------------------------------------------------------

    /// How an anchor sign-in (Apple / email / OIDC) lands on this device.
    public enum AnchorLanding {
        /// No vault on the account: a DEK was minted here (a fresh session);
        /// the first space save writes the vault.
        case fresh(HomeSession)
        /// This device's own wrap opened the account's vault.
        case unlocked(HomeSession, HomeVault.Contents)
        /// A vault exists that this device can't open — approving from a
        /// device you already use (or a passkey) unlocks it.
        case sealed(HomeSession)
        /// No vault, and this device can't keep a key (no keychain): the old
        /// token-only session, so nothing ever seals a vault nothing could open.
        case tokenOnly(HomeSession)

        public var session: HomeSession {
            switch self {
            case .fresh(let s), .unlocked(let s, _), .sealed(let s), .tokenOnly(let s): return s
            }
        }
    }

    /// The web's enterAnchorSession for the natives. Throws only when home
    /// can't be reached to look (the caller keeps a token-only session and
    /// says so).
    public static func landAnchor(token: String, created: Bool,
                                  client: HomeClient = HomeClient()) async throws -> AnchorLanding {
        if !created, let fetch = try await client.fetchBlob(token: token) {
            if let device = HomeDeviceKey.load(),
               let opened = unlockWithDevice(fetch.bytes, device: device) {
                return .unlocked(HomeSession(token: token, credentialID: "", dek: opened.dek), opened.contents)
            }
            return .sealed(HomeSession(token: token))
        }
        // No vault (or a brand-new account): mint the DEK here — but only if
        // this device can keep a key to wrap it to.
        guard HomeDeviceKey.ensure() != nil else { return .tokenOnly(HomeSession(token: token)) }
        let dek = HomeCrypto.generateDEK()
        HomeDeviceKey.trust(dek)
        var session = HomeSession(token: token, credentialID: "", dek: dek)
        session.fresh = true
        return .fresh(session)
    }

    /// This device's own wrap, opened — only to a DEK it trusts, and only if
    /// that DEK actually opens the envelope.
    static func unlockWithDevice(_ envelope: Data, device: HomeDeviceKey)
        -> (dek: SymmetricKey, contents: HomeVault.Contents)? {
        guard let keys = try? HomeCrypto.unpack(envelope).keys,
              let dek = device.unlock(keys: keys),
              let contents = try? HomeVault.open(envelope, dek: dek) else { return nil }
        return (dek, contents)
    }

    // ---- this device's wrap ----------------------------------------------------------

    /// Make sure this device's wrap and label are in the saved vault — at an
    /// unlock moment (a passkey restore, an approved hand-over, launch with an
    /// unlocked session). Quiet and best effort: false just means "next
    /// unlock retries". At the cap it refuses rather than evicts.
    @discardableResult
    public static func ensureDeviceWrap(session: HomeSession? = HomeSessionStore.load(),
                                        client: HomeClient = HomeClient()) async -> Bool {
        guard let session, let dek = session.dek, session.fresh != true,
              let device = HomeDeviceKey.ensure() else { return false }
        for _ in 0..<2 {
            guard let fetch = try? await client.fetchBlob(token: session.token),
                  let edit = try? addingDeviceWrap(fetch.bytes, dek: dek, device: device, now: nowMS)
            else { return false }
            // The DEK opens the account's vault and this device's own session
            // holds it — a legitimate arrival, so this device may trust it.
            HomeDeviceKey.trust(dek)
            guard case .sealed(let sealed) = edit else { return edit == .unchanged }
            // nil = a 409 (someone wrote meanwhile) or a transport error.
            if (try? await client.putBlob(token: session.token, bytes: sealed, ifMatch: fetch.version)) != nil {
                return true
            }
            // 409 — someone wrote meanwhile; refetch and re-apply.
        }
        return false
    }

    /// Sign-out's tidy-up: drop this device's wrap from the header (a
    /// header-only rewrite — no DEK needed), never the LAST way in. Best
    /// effort; a leftover wrap is harmless (its key is about to be wiped) and
    /// "Your devices" on the web can remove it.
    public static func retireDeviceWrap(token: String, client: HomeClient = HomeClient()) async {
        guard let device = HomeDeviceKey.load() else { return }
        for _ in 0..<2 {
            guard let fetch = try? await client.fetchBlob(token: token),
                  let keys = try? HomeCrypto.unpack(fetch.bytes).keys,
                  keys[device.entryName] != nil, keys.count > 1 else { return }
            var next = keys
            next.removeValue(forKey: device.entryName)
            guard let bytes = try? HomeCrypto.rekey(fetch.bytes, keys: next) else { return }
            if (try? await client.putBlob(token: token, bytes: bytes, ifMatch: fetch.version)) != nil {
                return
            }
        }
    }

    /// True when this device's wrap is the vault's ONLY way in — signing out
    /// here would strand the saved spaces, so sign-out says so first. False
    /// when unknown (offline, signed out, no vault).
    public static func isSoleWayIn(client: HomeClient = HomeClient()) async -> Bool {
        guard let session = HomeSessionStore.load(), session.dek != nil,
              let device = HomeDeviceKey.load(),
              let fetch = try? await client.fetchBlob(token: session.token),
              let keys = try? HomeCrypto.unpack(fetch.bytes).keys else { return false }
        return soleWayIn(keys: keys, deviceID: device.id)
    }

    static func soleWayIn(keys: [String: String], deviceID: String) -> Bool {
        keys.count == 1 && keys[HomeDeviceKey.entryName(deviceID)] != nil
    }

    /// An approved hand-over, verified: the DEK must open the account's vault
    /// as it stands. Returns the opened contents; the caller adopts the
    /// session, merges, then adds this device's own wrap.
    public static func openHandedOver(dek: SymmetricKey, token: String,
                                      client: HomeClient = HomeClient()) async throws -> HomeVault.Contents {
        guard let fetch = try await client.fetchBlob(token: token) else { throw HomeCryptoError.badBlob }
        let contents = try HomeVault.open(fetch.bytes, dek: dek)
        // A legitimate arrival: the person compared codes on both screens.
        HomeDeviceKey.trust(dek)
        return contents
    }
}
