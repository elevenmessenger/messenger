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
//   order, stars, names, credentials are upserted; vault-only entries (spaces
//   saved on another device or by URL alone) are preserved, tailed in their
//   relative order. Optimistic concurrency: one refetch+reapply on a 409.
// - Nothing is ever deleted from the vault by sync. Removing a space from the
//   backup is an explicit act on the home page, not a side effect of removing
//   it from one device.
public struct HomeSession: Codable {
    public var token: String        // home link token — transport auth, NOT a key
    public var credentialID: String // which enrolled passkey wraps our DEK
    public var dekB64: String       // the backup blob's DEK (base64url raw bytes)

    public var dek: SymmetricKey? {
        Data(base64urlEncoded: dekB64).map(SymmetricKey.init(data:))
    }

    public init(token: String, credentialID: String, dek: SymmetricKey) {
        self.token = token
        self.credentialID = credentialID
        self.dekB64 = dek.withUnsafeBytes { Data($0) }.base64urlEncodedString()
    }
}

public enum HomeSessionStore {
    static let account = "lchat.home.session"

    public static func load() -> HomeSession? {
        Keychain.load(HomeSession.self, account: account)
    }

    @discardableResult
    public static func save(_ session: HomeSession) -> Bool {
        Keychain.save(session, account: account)
    }

    public static func clear() {
        Keychain.clear(account: account)
    }
}

public enum HomeSync {
    /// Fire-and-forget push for UI mutation paths: no-op unless signed in.
    /// Serialised on a single task chain so two quick star-taps can't interleave
    /// their read-modify-write cycles and drop one.
    public static func pushSoon(instances: [SavedInstance]) {
        guard let session = HomeSessionStore.load() else { return }
        queue = (queue ?? Task {}).then {
            await push(instances: instances, session: session)
        }
    }

    private static var queue: Task<Void, Never>?

    /// Silent vault fetch with the stored session (no ceremony — the DEK is
    /// all it needs): the foreground pull that carries changes made on the
    /// home page (or another device) INTO this one. Returns nil when signed
    /// out, offline, or the blob is gone. Rate-limited so scene-phase churn
    /// doesn't hammer home.
    public static func pull(minInterval: TimeInterval = 20) async -> HomeVault.Contents? {
        guard let session = HomeSessionStore.load(), let dek = session.dek else { return nil }
        if let last = lastPull, Date().timeIntervalSince(last) < minInterval { return nil }
        lastPull = Date()
        guard let fetch = try? await HomeClient().fetchBlob(token: session.token),
              let contents = try? HomeVault.open(fetch.bytes, dek: dek) else { return nil }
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
        guard let dek = session.dek else { return false }
        for _ in 0..<2 {
            guard let fetch = try? await client.fetchBlob(token: session.token),
                  var obj = try? HomeVault.openRawObject(fetch.bytes, dek: dek) else { return false }

            let existing = (obj["servers"] as? [[String: Any]]) ?? []
            var byUrl: [String: [String: Any]] = [:]
            for e in existing { if let u = e["url"] as? String { byUrl[u] = e } }

            // Device servers first, in device order — each PATCHED onto its
            // existing vault entry so unknown fields survive.
            var servers: [[String: Any]] = []
            for inst in instances {
                var e = byUrl.removeValue(forKey: inst.origin) ?? [:]
                e["url"] = inst.origin
                // Only write a name we actually know — the device's ignorance
                // must not delete one another client stored.
                if !inst.groupName.isEmpty { e["name"] = inst.groupName }
                if inst.isStarred { e["starred"] = true } else { e.removeValue(forKey: "starred") }
                if inst.isArchived { e["archived"] = true } else { e.removeValue(forKey: "archived") }
                var creds = (e["credentials"] as? [String: Any]) ?? [:]
                creds["token"] = inst.deviceToken
                creds["userPub"] = inst.userPub
                creds["userPriv"] = inst.userPriv
                creds["name"] = inst.screenName
                e["credentials"] = creds
                servers.append(e)
            }
            // Vault-only entries survive verbatim, tailed in their relative order.
            for e in existing {
                if let u = e["url"] as? String, byUrl[u] != nil { servers.append(e) }
            }
            obj["servers"] = servers

            guard let sealed = try? HomeVault.sealRawObject(obj, existingEnvelope: fetch.bytes,
                                                            dek: dek)
            else { return false }
            if let _ = try? await client.putBlob(token: session.token, bytes: sealed,
                                                 ifMatch: fetch.version) {
                return true
            }
            // nil = 409 (someone else wrote meanwhile) → loop refetches + reapplies.
        }
        return false
    }
}

private extension Task where Success == Void, Failure == Never {
    /// Chain a follow-on operation after this task, preserving order.
    func then(_ op: @escaping () async -> Void) -> Task<Void, Never> {
        Task { await self.value; await op() }
    }
}
