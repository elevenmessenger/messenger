import CryptoKit
import Foundation

// 🤖 Keeping the device's server list and the home backup in lockstep.
//
// After a sign-in the app holds a HomeSession — the home LINK TOKEN (bearer;
// auth only) plus the blob DEK — persisted in the Keychain so routine changes
// (star, reorder, add) sync without re-running Face ID each time. Storing the
// DEK adds no new exposure class: it decrypts the backup blob, whose contents
// (each server's credentials) already live in this same Keychain via
// InstancesStore. Neither the DEK nor anything it opens ever leaves the device;
// the server still only ever sees the sealed envelope.
//
// Sync model (v1, deliberately simple):
// - PULL (sign-in): the vault wins — its membership, order and stars are applied
//   to the device; device-only servers are kept, tailed, and pushed back up.
// - PUSH (any local change): the device's list wins for the servers it knows —
//   order, stars and names are upserted, and credentials by SpaceKeys' rule;
//   vault-only entries (spaces saved on another device or by URL alone) are
//   preserved, tailed in their relative order. Optimistic concurrency: one refetch+reapply on a 409.
// - Nothing is ever deleted from the vault by sync. Removing a space from the
//   backup is an explicit act on the home page, not a side effect of removing
//   it from one device.
// - But a removal made THERE must stick: the home page leaves a tombstone
//   (HomeVault.Tombstone), which push honours (never re-upsert a copy older
//   than its tombstone; a deliberate re-add clears it) and pull applies (drop
//   the local copy). Without this, any signed-in device resurrected deleted
//   entries on its next sync.
public struct HomeSession: Codable {
    public var token: String        // home link token — transport auth, NOT a key
    public var credentialID: String // which enrolled passkey wraps our DEK
    public var dekB64: String       // the backup blob's DEK (base64url raw bytes)
    /// 🤖 True while this DEK was MINTED here for an account with no vault
    /// and nothing has been written under it yet (a fresh Apple/email/OIDC
    /// account — HomeSync.landAnchor). Only such a session may create the
    /// account's first vault (on the first space save); if another device
    /// creates one first, this session demotes to sealed instead.
    public var fresh: Bool?
    /// 🤖 The device-session tag this token was bound to at home
    /// (HomeDeviceRemoval.sessionTag; home/devicesessions.go) — so binding
    /// happens once per sign-in, not on every launch. Nil = not yet.
    public var bound: String?

    public var dek: SymmetricKey? {
        guard !dekB64.isEmpty else { return nil }   // anchor sessions carry no DEK
        return Data(base64urlEncoded: dekB64).map(SymmetricKey.init(data:))
    }

    public init(token: String, credentialID: String, dek: SymmetricKey) {
        self.token = token
        self.credentialID = credentialID
        self.dekB64 = dek.withUnsafeBytes { Data($0) }.base64urlEncodedString()
    }

    /// An anchor session (Sign in with Apple / an email code): the link
    /// token alone. It authenticates every home call, but no passkey PRF was
    /// in play, so there is no DEK — vault sync parks (pull/push quietly
    /// no-op on the nil dek) until a passkey sign-in upgrades this session
    /// in place.
    public init(token: String) {
        self.token = token
        self.credentialID = ""
        self.dekB64 = ""
    }
}

public enum HomeSessionStore {
    // Scoped by the resolved home base: production keeps the account name it
    // has always had, an overridden base (Debug-only, HomeBase) gets its own —
    // the dev home's accounts are entirely separate, so a token/DEK minted
    // against one base must never be loaded against another.
    static var account: String { "lchat.home.session" + HomeBase.storageSuffix }

    public static func load() -> HomeSession? {
        Keychain.load(HomeSession.self, account: account)
    }

    @discardableResult
    public static func save(_ session: HomeSession) -> Bool {
        defer { announce() }
        LockedOut.sessionStored(session)
        return Keychain.save(session, account: account)
    }

    public static func clear() {
        Keychain.clear(account: account)
        // A ceremony proof belongs to the session that minted it — switching
        // account or being signed out remotely must not leave the previous
        // account's "you just proved it's you" lying around for the next one.
        HomeCeremonyProof.drop()
        WayIn.settle() // that account's owed step isn't the next one's
        LockedOut.sessionStored(nil)
        announce()
    }

    /// 🤖 Posted (on main) whenever the stored session changes — including
    /// the quiet ones sync makes in the background (a fresh vault's first
    /// write, a demotion to sealed), so every surface's published flags
    /// follow without each one polling the keychain.
    public static let didChange = Notification.Name("lchat.home.session.didChange")

    private static func announce() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
    }
}

public enum HomeSync {
    /// Fire-and-forget push for UI mutation paths: no-op unless signed in.
    /// Serialised on a single task chain so two quick star-taps can't interleave
    /// their read-modify-write cycles and drop one.
    public static func pushSoon(instances: [SavedInstance]) {
        guard HomeSessionStore.load() != nil else { return }
        // 🤖 Every queued push reports how it ended (HomeSaveStatus), so a
        // write that didn't land shows as a standing inline line with a
        // Retry instead of vanishing silently.
        Task { @MainActor in HomeSaveStatus.shared.noteSaving() }
        queue = (queue ?? Task {}).then {
            // 🤖 Read the session when the push RUNS, not when it was queued:
            // an earlier push in the chain may have written the first vault
            // (clearing `fresh`) or demoted the session to sealed.
            let outcome: HomePushOutcome
            if let session = HomeSessionStore.load() {
                outcome = await pushOutcome(instances: instances, session: session)
            } else {
                outcome = .signedOut
            }
            await MainActor.run { HomeSaveStatus.shared.note(outcome) }
        }
    }

    private static var queue: Task<Void, Never>?

    /// Silent vault fetch with the stored session (no ceremony — the DEK is
    /// all it needs): the foreground pull that carries changes made on the
    /// home page (or another device) INTO this one. Returns nil when signed
    /// out, offline, or the blob is gone. Rate-limited so scene-phase churn
    /// doesn't hammer home.
    public static func pull(minInterval: TimeInterval = 20) async -> HomeVault.Contents? {
        guard var session = HomeSessionStore.load(), var dek = session.dek else { return nil }
        await HeldList.look() // 🤖 an old list, after a fresh start: once per key used here
        if let last = lastPull, Date().timeIntervalSince(last) < minInterval { return nil }
        lastPull = Date()
        guard let fetch = try? await HomeClient().fetchBlob(token: session.token) else { return nil }
        if (try? HomeVault.open(fetch.bytes, dek: dek)) == nil {
            // 🤖 The list has a new key: another device made it first, or
            // started fresh. This device is locked, not empty; say so.
            guard let next = rekeyed(session, envelope: fetch.bytes), let key = next.dek else {
                if HomeSessionStore.load()?.dek == nil {
                    await MainActor.run { HomeSaveStatus.shared.note(.locked) }
                }
                return nil
            }
            (session, dek) = (next, key)
        }
        guard let contents = try? HomeVault.open(fetch.bytes, dek: dek) else { return nil }
        if session.fresh == true { markWritten(session) }
        // 🤖 Removed in "Your devices" while this device kept the DEK: the
        // vault carries its tombstone — sign out of home instead of syncing.
        if let device = HomeDeviceKey.load(),
           let obj = try? HomeVault.openRawObject(fetch.bytes, dek: dek),
           HomeDeviceRemoval.isTombstoned(obj: obj, id: device.id) {
            HomeRemoval.signOutRemoved()
            return nil
        }
        return contents
    }

    private static var lastPull: Date?

    /// Upsert the device's list (order + stars + credentials) into the vault.
    /// Works on the RAW JSON object and patches only the fields this build
    /// owns, so anything a newer web/app build stored — unknown top-level
    /// keys, per-server or per-credentials fields — rides through untouched
    /// (the web spread-merges the same way; a strict-Codable re-encode here
    /// would strip them vault-wide on the first star-tap).
    /// Returns true when the write landed (retries once on a version race).
    @discardableResult
    public static func push(instances: [SavedInstance], session: HomeSession,
                            client: HomeClient = HomeClient()) async -> Bool {
        await pushOutcome(instances: instances, session: session, client: client) == .landed
    }

    /// 🤖 push, saying HOW it ended — what HomeSaveStatus turns into the
    /// inline "not saved yet" / "unlock to save" lines. Same retry as ever
    /// (one refetch + reapply on a version race).
    public static func pushOutcome(instances: [SavedInstance], session: HomeSession,
                                   client: HomeClient = HomeClient()) async -> HomePushOutcome {
        var session = session
        guard var dek = session.dek else { return .locked }
        for _ in 0..<2 {
            let fetched: HomeClient.BlobFetch?
            do { fetched = try await client.fetchBlob(token: session.token) } catch { return .failed }
            guard let fetch = fetched else {
                // 🤖 No vault yet. Only a session that MINTED its DEK for this
                // blob-less account may create one, and only once there's a
                // space to save — nothing is written before that, so
                // blob-existence stays home's creation-eligibility gate (the
                // web's startVaultHere rule).
                guard session.fresh == true else { return .failed }
                guard !instances.isEmpty else { return .nothingToWrite }
                switch await createFirstVault(instances: instances, session: session, dek: dek,
                                              client: client) {
                case .landed:
                    markWritten(session)
                    SpaceKeys.update { $0.saw(instances.filter { !$0.userPriv.isEmpty }.map { ($0.origin, $0.userPub) }, freshAt: nil) }
                    WayIn.owe() // one device's key is now all there is
                    return .landed
                case .raced:
                    continue // another device wrote first — refetch (and likely demote)
                case .failed:
                    return .failed
                }
            }
            if (try? HomeVault.openRawObject(fetch.bytes, dek: dek)) == nil {
                // 🤖 The list has a new key (another device made it first, or
                // started fresh): locked here, and the unlock will save these.
                guard let next = rekeyed(session, envelope: fetch.bytes), let key = next.dek else {
                    return HomeSessionStore.load()?.dek == nil ? .locked : .failed
                }
                (session, dek) = (next, key)
            }
            guard let obj = try? HomeVault.openRawObject(fetch.bytes, dek: dek) else { return .failed }
            if session.fresh == true { markWritten(session) }
            // 🤖 This device was removed in "Your devices": stop writing.
            if let device = HomeDeviceKey.load(), HomeDeviceRemoval.isTombstoned(obj: obj, id: device.id) {
                HomeRemoval.signOutRemoved()
                return .signedOut
            }

            let patched = patchedVault(obj, instances: instances, keys: SpaceKeys.load())
            guard let sealed = try? HomeVault.sealRawObject(patched, existingEnvelope: fetch.bytes,
                                                            dek: dek)
            else { return .failed }
            if let _ = try? await client.putBlob(token: session.token, bytes: sealed,
                                                 ifMatch: fetch.version) {
                if addsASpace(before: obj, after: patched) { WayIn.owe() }
                SpaceKeys.update { $0.saw(savedKeys(patched), freshAt: freshAt(patched)) }
                return .landed
            }
            // nil = 409 (someone else wrote meanwhile) → loop refetches + reapplies.
        }
        return .failed
    }

    /// 🤖 Did this write put a space on the list that wasn't there? A star or
    /// a new order isn't a moment to ask for a second way in; a join is.
    static func addsASpace(before: [String: Any], after: [String: Any]) -> Bool {
        func urls(_ o: [String: Any]) -> Set<String> {
            Set(((o["servers"] as? [[String: Any]]) ?? []).compactMap { $0["url"] as? String })
        }
        return !urls(after).subtracting(urls(before)).isEmpty
    }

    /// The list's "started fresh" date, as HomeVault.Contents.freshAt reads it.
    static func freshAt(_ obj: [String: Any]) -> Double? {
        ((obj["fresh"] as? [String: Any])?["at"] as? NSNumber)?.doubleValue
    }

    /// The key saved for each space, for SpaceKeys to remember.
    static func savedKeys(_ obj: [String: Any]) -> [(url: String, pub: String)] {
        ((obj["servers"] as? [[String: Any]]) ?? []).compactMap { e in
            guard let url = e["url"] as? String, let c = e["credentials"] as? [String: Any],
                  let pub = c["userPub"] as? String, let priv = c["userPriv"] as? String, !priv.isEmpty else { return nil }
            return (url, pub)
        }
    }

    /// The pure patch step of push — the device's list upserted into the raw
    /// vault object. Split from the network loop so the merge rules (unknown-
    /// field round-trip, tombstone skip/clear) are unit-testable.
    static func patchedVault(_ obj: [String: Any], instances: [SavedInstance],
                             keys: SpaceKeys = SpaceKeys()) -> [String: Any] {
        var obj = obj
        let existing = (obj["servers"] as? [[String: Any]]) ?? []
        var byUrl: [String: [String: Any]] = [:]
        for e in existing { if let u = e["url"] as? String { byUrl[u] = e } }

        // Removal tombstones (written by the home page — see HomeVault
        // .Tombstone): a server the user deleted there must NOT be
        // re-upserted just because this device still holds a copy. Only a
        // copy gained AFTER the removal (a deliberate re-add) wins — and
        // clears the tombstone so every other client follows.
        var removed = (obj["removed"] as? [[String: Any]]) ?? []
        func tombstoneTS(_ url: String) -> Double {
            for t in removed where (t["url"] as? String) == url {
                return (t["ts"] as? NSNumber)?.doubleValue ?? 0
            }
            return 0
        }

        // Device servers first, in device order — each PATCHED onto its
        // existing vault entry so unknown fields survive.
        var servers: [[String: Any]] = []
        for inst in instances {
            let ts = tombstoneTS(inst.origin)
            if ts > 0 {
                if (inst.addedAt ?? 0) > ts {
                    removed.removeAll { ($0["url"] as? String) == inst.origin }
                } else {
                    // Deleted on the home page after we got it — skip (the
                    // next pull drops our local copy too). Consume any
                    // vault entry so the tail below can't resurrect it.
                    byUrl.removeValue(forKey: inst.origin)
                    continue
                }
            }
            var e = byUrl.removeValue(forKey: inst.origin) ?? [:]
            e["url"] = inst.origin
            // Only write a name we actually know — the device's ignorance
            // must not delete one another client stored.
            if !inst.groupName.isEmpty { e["name"] = inst.groupName }
            if inst.isStarred { e["starred"] = true } else { e.removeValue(forKey: "starred") }
            if inst.isArchived { e["archived"] = true } else { e.removeValue(forKey: "archived") }
            var creds = (e["credentials"] as? [String: Any]) ?? [:]
            // 🤖 A copy without a key never replaces one that has it (the web's
            // rule too: home/web/static/savedmerge.js), and a different key only
            // replaces the saved one when it's known to be newer (SpaceKeys).
            let hasKey = !inst.deviceToken.isEmpty && !inst.userPriv.isEmpty
            if creds.isEmpty || (hasKey && keys.replaces(creds, with: inst)) {
                PQSeedCarry.patch(&creds, with: inst) // before the identity fields change
                creds["token"] = inst.deviceToken
                creds["userPub"] = inst.userPub
                creds["userPriv"] = inst.userPriv
                creds["name"] = inst.screenName
                e["credentials"] = creds
            }
            servers.append(e)
        }
        // Vault-only entries survive verbatim, tailed in their relative
        // order — except tombstoned ones, which an old client re-pushed
        // after the removal; dropping them here heals the vault.
        for e in existing {
            guard let u = e["url"] as? String, byUrl[u] != nil else { continue }
            if tombstoneTS(u) > 0 { continue }
            servers.append(e)
        }
        obj["servers"] = servers
        if removed.isEmpty { obj.removeValue(forKey: "removed") } else { obj["removed"] = removed }
        return obj
    }
}

private extension Task where Success == Void, Failure == Never {
    /// Chain a follow-on operation after this task, preserving order.
    func then(_ op: @escaping () async -> Void) -> Task<Void, Never> {
        Task { await self.value; await op() }
    }
}
