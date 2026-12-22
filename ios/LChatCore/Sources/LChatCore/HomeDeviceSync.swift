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
        case removed             // 🤖 this device was removed in "Your devices"
    }

    /// `envelope` with `device`'s wrap and label added (a missing label alone
    /// is just added — the wrap there is kept). Every other keys-map entry and
    /// object field rides through. Throws when `dek` doesn't open it.
    /// 🤖 A device removed in "Your devices" (its tombstone is in force) is
    /// `.removed` — unless `explicit` (a person just approved it, or used a
    /// passkey here), which clears the tombstone and re-adds it with a fresh
    /// `added`, outliving the tombstone in every other writer's copy.
    static func addingDeviceWrap(_ envelope: Data, dek: SymmetricKey, device: HomeDeviceKey,
                                 now: Double, explicit: Bool = false) throws -> DeviceWrapEdit {
        var obj = try HomeVault.openRawObject(envelope, dek: dek)
        let keys = try HomeCrypto.unpack(envelope).keys
        let removedHere = HomeDeviceRemoval.isTombstoned(obj: obj, id: device.id)
        if removedHere {
            guard explicit else { return .removed }
            obj = HomeDeviceRemoval.withoutTombstone(obj: obj, id: device.id)
        }
        guard removedHere || HomeDeviceKey.needsWrap(obj: obj, keys: keys, id: device.id) else { return .unchanged }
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
    /// 🤖 `explicit`: a person just unlocked here (a passkey, an approval
    /// from another device) — the only kind of unlock that may bring back a
    /// device removed in "Your devices". The launch-time call is automatic:
    /// finding this device's tombstone signs it out instead (HomeRemoval).
    @discardableResult
    public static func ensureDeviceWrap(session: HomeSession? = HomeSessionStore.load(),
                                        explicit: Bool = false,
                                        client: HomeClient = HomeClient()) async -> Bool {
        guard let session, let dek = session.dek, session.fresh != true,
              let device = HomeDeviceKey.ensure() else { return false }
        for _ in 0..<2 {
            guard let fetch = try? await client.fetchBlob(token: session.token),
                  let edit = try? addingDeviceWrap(fetch.bytes, dek: dek, device: device, now: nowMS,
                                                   explicit: explicit)
            else { return false }
            if edit == .removed {
                HomeRemoval.signOutRemoved()
                return false
            }
            // The DEK opens the account's vault and this device's own session
            // holds it — a legitimate arrival, so this device may trust it.
            HomeDeviceKey.trust(dek)
            guard case .sealed(let sealed) = edit else {
                if edit == .unchanged { await bindDevice(session: session, dek: dek, device: device, client: client) }
                return edit == .unchanged
            }
            // nil = a 409 (someone wrote meanwhile) or a transport error.
            if (try? await client.putBlob(token: session.token, bytes: sealed, ifMatch: fetch.version)) != nil {
                await bindDevice(session: session, dek: dek, device: device, client: client)
                return true
            }
            // 409 — someone wrote meanwhile; refetch and re-apply.
        }
        return false
    }

    /// 🤖 Bind this sign-in's home session to this device's tag
    /// (home/devicesessions.go), once per token — so removing this device
    /// elsewhere signs it out. Quiet and best effort.
    static func bindDevice(session: HomeSession, dek: SymmetricKey, device: HomeDeviceKey,
                           client: HomeClient) async {
        let tag = HomeDeviceRemoval.sessionTag(
            revokeKeyB64: HomeDeviceRemoval.revokeKey(dek: dek, deviceID: device.id))
        if HomeSessionStore.load()?.bound == tag { return }
        guard await client.bindDeviceSession(token: session.token, tag: tag),
              var cur = HomeSessionStore.load(), cur.token == session.token else { return }
        cur.bound = tag
        HomeSessionStore.save(cur)
    }

    // ---- 🤖 "Your devices" (the web's account-menu list, natively) ---------------------

    /// Every device whose own wrap can open the saved list (rows), plus how
    /// many other ways in (passkeys, a newer build's kinds) exist.
    public static func deviceRows(session: HomeSession? = HomeSessionStore.load(),
                                  client: HomeClient = HomeClient()) async throws
        -> (rows: [HomeDeviceRemoval.Row], others: Int) {
        guard let session, let dek = session.dek,
              let fetch = try await client.fetchBlob(token: session.token) else { return ([], 0) }
        let obj = try HomeVault.openRawObject(fetch.bytes, dek: dek)
        let keys = try HomeCrypto.unpack(fetch.bytes).keys
        let rows = HomeDeviceRemoval.rows(obj: obj, keys: keys, currentID: HomeDeviceKey.load()?.id ?? "")
        return (rows, keys.count - rows.count)
    }

    public enum RemoveError: LocalizedError, Equatable {
        case lastWayIn, failed
        public var errorDescription: String? {
            switch self {
            case .lastWayIn: return "That’s the only thing that can open your spaces — add another way to unlock before removing it."
            case .failed: return "Couldn’t remove that device — try again."
            }
        }
    }

    /// Remove another device so it sticks: sign it out at home first (if
    /// that fails nothing has changed and Remove can be tried again), then
    /// drop its wrap and leave a tombstone in the vault — re-read and
    /// re-applied on a save race. Never the last way in. True when a wrap
    /// was removed (false = it was already gone).
    public static func removeDevice(id: String, session: HomeSession? = HomeSessionStore.load(),
                                    client: HomeClient = HomeClient()) async throws -> Bool {
        guard let session, let dek = session.dek else { throw RemoveError.failed }
        do {
            _ = try await client.revokeDeviceSession(
                token: session.token, revokeKey: HomeDeviceRemoval.revokeKey(dek: dek, deviceID: id))
        } catch {
            throw RemoveError.failed
        }
        for _ in 0..<3 {
            guard let fetch = try? await client.fetchBlob(token: session.token) else { throw RemoveError.failed }
            guard let obj = try? HomeVault.openRawObject(fetch.bytes, dek: dek),
                  let keys = try? HomeCrypto.unpack(fetch.bytes).keys else { throw RemoveError.failed }
            let had = keys[HomeDeviceKey.entryName(id)] != nil
            if had && keys.count < 2 { throw RemoveError.lastWayIn }
            let next = HomeDeviceRemoval.withRemovedDevice(obj: obj, keys: keys, id: id, now: nowMS)
            guard let sealed = try? HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek) else {
                throw RemoveError.failed
            }
            if (try? await client.putBlob(token: session.token, bytes: sealed, ifMatch: fetch.version)) != nil {
                return had
            }
        }
        throw RemoveError.failed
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

    /// 🤖 What signing out here (which deletes this device's key) would leave.
    public enum SignOutRisk: Equatable {
        /// A phrase or passkey still opens the spaces, or it isn't known
        /// (offline, signed out, no vault).
        case none
        /// Nothing would: this device's key is the vault's ONE way in.
        case onlyThisDevice
        /// Only other devices' keys, any of which may already be gone.
        case onlyDevices
    }

    /// Looked up before the sign-out confirmation, which says so first.
    public static func signOutRisk(client: HomeClient = HomeClient()) async -> SignOutRisk {
        guard let session = HomeSessionStore.load(), session.dek != nil,
              let device = HomeDeviceKey.load(),
              let fetch = try? await client.fetchBlob(token: session.token),
              let keys = try? HomeCrypto.unpack(fetch.bytes).keys else { return .none }
        return signOutRisk(keys: keys, deviceID: device.id,
                           livePasskeys: livePasskeys(try? await client.anchors(token: session.token)))
    }

    static func signOutRisk(keys: [String: String], deviceID: String, livePasskeys: Set<String>?) -> SignOutRisk {
        guard keys[HomeDeviceKey.entryName(deviceID)] != nil,
              !HomeDeviceKey.hasWayInBeyondDevices(keys, livePasskeys: livePasskeys) else { return .none }
        return HomeDeviceKey.deviceWrapCount(keys) == 1 ? .onlyThisDevice : .onlyDevices
    }

    /// The account's passkey ids; nil when the listing didn't load.
    static func livePasskeys(_ anchors: [HomeClient.AnchorEntry]?) -> Set<String>? {
        anchors.map { Set($0.filter { $0.kind == "passkey" }.map(\.id)) }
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
