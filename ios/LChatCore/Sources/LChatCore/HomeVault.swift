import CryptoKit
import Foundation

// 🤖 The decrypted backup's contents + the read/modify/write cycle against the
// home server. The blob JSON matches the web's exactly:
//   { v:1, servers:[ { url, name?, starred?, credentials:{token,userPub,userPriv,name?} } ] }
// The ARRAY ORDER is the master order; `starred` is a per-server boolean. The
// list renders as a **Starred** group and the rest, each keeping its own relative
// array order. home/web/static/serverlist.js is the shared contract — these pure
// helpers mirror it exactly (HomeVaultTests ports its test), so the native rail
// and the home page sort a member's spaces identically.
// Writes are last-writer-wins per url with optimistic-concurrency retry.
public struct HomeVault {
    public struct Server: Codable, Equatable {
        public var url: String
        public var name: String?
        public var starred: Bool?
        // Archived: hidden from the rail + overflow, kept in the account.
        // Native-first field — home's web UI doesn't render it yet, but its
        // spread-merge writes preserve it (as does the native raw-JSON push).
        public var archived: Bool?
        // Optional: home can hold a credential-less entry (a space saved by URL
        // alone — home.js pushes bare {url, name}). Restore skips those; a native
        // push must preserve them untouched.
        public var credentials: Credentials?

        public struct Credentials: Codable, Equatable {
            public var token: String
            public var userPub: String
            public var userPriv: String
            public var name: String?
            // The post-quantum seed, when the member has one (SavedInstance.userPqPriv).
            public var userPqPriv: String?

            public init(token: String, userPub: String, userPriv: String, name: String? = nil,
                        userPqPriv: String? = nil) {
                self.token = token
                self.userPub = userPub
                self.userPriv = userPriv
                self.name = name
                self.userPqPriv = userPqPriv
            }
        }

        public var isStarred: Bool { starred ?? false }
        public var isArchived: Bool { archived ?? false }

        public init(url: String, name: String? = nil, starred: Bool? = nil,
                    archived: Bool? = nil, credentials: Credentials? = nil) {
            self.url = url
            self.name = name
            self.starred = starred
            self.archived = archived
            self.credentials = credentials
        }
    }

    // A removal made on the home page — { url, ts } (epoch ms, newest wins per
    // url), the blob's top-level `removed` list. Sync never deletes, so without
    // these every signed-in device re-upserts a deleted server on its next
    // push; a tombstone newer than the device copy's addedAt makes the removal
    // stick (drop locally, never re-push), while a space deliberately re-added
    // AFTER the removal clears its tombstone and wins. serverlist.js is the
    // shared contract — keep the two in lockstep.
    public struct Tombstone: Codable, Equatable {
        public var url: String
        public var ts: Double

        public init(url: String, ts: Double) {
            self.url = url
            self.ts = ts
        }
    }

    public struct Contents: Codable {
        public var v: Int
        public var servers: [Server]
        // Optional so pre-tombstone blobs decode; nil and [] read the same.
        public var removed: [Tombstone]?
        /// 🤖 Set when the person started fresh and this list replaced a locked one.
        public var fresh: Fresh?
        public var freshAt: Double? { fresh?.at }

        public init(v: Int = 1, servers: [Server], removed: [Tombstone]? = nil, fresh: Fresh? = nil) {
            self.v = v
            self.servers = servers
            self.removed = removed
            self.fresh = fresh
        }
    }

    /// 🤖 When a list was started fresh (epoch ms). Reading one never fails: a
    /// date this build can't read mustn't lock someone out of their spaces.
    public struct Fresh: Codable {
        public var at: Double?
        public init(at: Double?) { self.at = at }
        public init(from decoder: Decoder) {
            at = try? decoder.container(keyedBy: CodingKeys.self).decode(Double.self, forKey: .at)
        }
    }

    /// When `url` was removed on the home page (epoch ms), or 0 if it wasn't —
    /// mirrors serverlist.js tombstonedAt. Callers compare against a device
    /// copy's addedAt (missing → 0, so pre-feature entries always lose).
    public static func tombstonedAt(_ removed: [Tombstone]?, url: String) -> Double {
        removed?.first(where: { $0.url == url })?.ts ?? 0
    }

    // ---- pure list helpers (mirror serverlist.js — keep in lockstep) --------

    /// Split into (starred, others), each preserving its own array order.
    public static func partition(_ servers: [Server]) -> (starred: [Server], others: [Server]) {
        var starred: [Server] = [], others: [Server] = []
        for s in servers { if s.isStarred { starred.append(s) } else { others.append(s) } }
        return (starred, others)
    }

    /// Flip a server's starred flag AND reposition it: starring sends it to the
    /// END of the Starred group; unstarring sends it to the TOP of the rest —
    /// both the boundary between the two groups. Returns a NEW array (never
    /// mutates the input); an unknown url passes through unchanged.
    public static func toggleStar(_ servers: [Server], url: String) -> [Server] {
        guard let target = servers.first(where: { $0.url == url }) else { return servers }
        var updated = target
        updated.starred = target.isStarred ? nil : true   // nil ⇒ omitted, like the web's drop
        let starred = servers.filter { $0.url != url && $0.isStarred }
        let others = servers.filter { $0.url != url && !$0.isStarred }
        return starred + [updated] + others
    }

    /// Split into (active, archived), each preserving its own array order — the
    /// first cut rendering makes, before active splits into starred/others.
    public static func partitionArchived(_ servers: [Server]) -> (active: [Server], archived: [Server]) {
        var active: [Server] = [], archived: [Server] = []
        for s in servers { if s.isArchived { archived.append(s) } else { active.append(s) } }
        return (active, archived)
    }

    /// Set a server's archived flag AND reposition it, keeping the master order
    /// active-first-then-archived (mirrors serverlist.js setArchived):
    /// archiving drops `starred` (an archived space leaves the rail) and lands
    /// at the TOP of the archived group; unarchiving lands at the BOTTOM of the
    /// active list — a returning space rejoins at the back, not ahead of the
    /// spaces you kept. Both are the boundary between the two groups, so the
    /// move is a single insert there. Returns a NEW array; an unknown url
    /// passes through unchanged.
    public static func setArchived(_ servers: [Server], url: String, _ on: Bool) -> [Server] {
        guard let target = servers.first(where: { $0.url == url }) else { return servers }
        var updated = target
        updated.archived = on ? true : nil   // nil ⇒ omitted, like the web's drop
        if on { updated.starred = nil }      // leaving the rail
        let starred = servers.filter { $0.url != url && $0.isStarred && !$0.isArchived }
        let others = servers.filter { $0.url != url && !$0.isStarred && !$0.isArchived }
        let archived = servers.filter { $0.url != url && $0.isArchived }
        return starred + others + [updated] + archived
    }

    /// Swap the entry at `url` with its nearest SAME-GROUP neighbour in `dir`
    /// (-1 = up, +1 = down), skipping the other group; unchanged if it's already
    /// at an end of its list. The keyboard-reorder fallback.
    public static func moveInGroup(_ servers: [Server], url: String, dir: Int) -> [Server] {
        var arr = servers
        guard let i = arr.firstIndex(where: { $0.url == url }) else { return arr }
        let group = arr[i].isStarred
        var j = i + dir
        while j >= 0, j < arr.count, arr[j].isStarred != group { j += dir }
        guard j >= 0, j < arr.count else { return arr }
        arr.swapAt(i, j)
        return arr
    }

    /// Reorder to match `urlsInOrder` (the full top-to-bottom display order);
    /// entries whose url isn't listed keep their relative order at the end.
    /// Each entry (with its starred flag + credentials) is preserved.
    public static func order(_ servers: [Server], urlsInOrder: [String]) -> [Server] {
        var byUrl = Dictionary(servers.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Server] = []
        for url in urlsInOrder {
            if let s = byUrl.removeValue(forKey: url) { out.append(s) }
        }
        for s in servers where byUrl[s.url] != nil { out.append(s) }
        return out
    }

    // ---- open a fetched blob with a PRF output ------------------------------

    /// Decrypt a fetched envelope: find our credential's wrapped DEK, unwrap it
    /// with the PRF-derived KEK, open the blob. Returns nil if this passkey
    /// isn't one of the backup's keys.
    public static func open(_ bytes: Data, credentialID: String, prf: Data)
        throws -> (contents: Contents, dek: SymmetricKey)? {
        let (keys, _) = try HomeCrypto.unpack(bytes)
        guard let wrapped = keys[credentialID] else { return nil }
        let kek = HomeCrypto.kekFromPRF(prf)
        let dek = try HomeCrypto.unwrapDEK(wrapped, kek: kek)
        let (objJSON, _) = try HomeCrypto.openBlob(bytes, dek: dek)
        let contents = try JSONDecoder().decode(Contents.self, from: objJSON)
        return (contents, dek)
    }

    /// Open a fetched envelope with an already-unwrapped DEK (a persisted home
    /// session) — no passkey ceremony needed for routine sync reads.
    public static func open(_ bytes: Data, dek: SymmetricKey) throws -> Contents {
        let (objJSON, _) = try HomeCrypto.openBlob(bytes, dek: dek)
        return try JSONDecoder().decode(Contents.self, from: objJSON)
    }

    /// The decrypted blob as a RAW JSON object — for read-modify-write cycles
    /// (HomeSync.push), which must round-trip fields this build doesn't know:
    /// the web spread-merges unknown keys, and a native writer that re-encoded
    /// through strict Codable would silently strip them vault-wide.
    public static func openRawObject(_ bytes: Data, dek: SymmetricKey) throws -> [String: Any] {
        let (objJSON, _) = try HomeCrypto.openBlob(bytes, dek: dek)
        return (try JSONSerialization.jsonObject(with: objJSON) as? [String: Any]) ?? [:]
    }

    /// Re-seal a raw object under the same DEK, keeping the existing wrapped-key
    /// header (openRawObject's write-back partner).
    public static func sealRawObject(_ obj: [String: Any], existingEnvelope: Data,
                                     dek: SymmetricKey) throws -> Data {
        let (keys, _) = try HomeCrypto.unpack(existingEnvelope)
        return try sealRawObject(obj, keys: keys, dek: dek)
    }

    /// 🤖 Seal a raw object under an explicit keys map — for the edits that
    /// change the header itself (this device's wrap, a first vault). Callers
    /// pass the map they fetched with only their own entry touched: every
    /// other entry rides through (the vault-keys contract).
    public static func sealRawObject(_ obj: [String: Any], keys: [String: String],
                                     dek: SymmetricKey) throws -> Data {
        let objJSON = try JSONSerialization.data(withJSONObject: obj)
        return try HomeCrypto.sealBlob(objJSON: objJSON, dek: dek, keys: keys)
    }

    /// A brand-new envelope for a first backup: fresh random DEK, wrapped only
    /// to this passkey (via its PRF-derived KEK) — the web's createBlobFor.
    public static func sealFresh(_ contents: Contents, credentialID: String, prf: Data)
        throws -> (bytes: Data, dek: SymmetricKey) {
        let dek = SymmetricKey(size: .bits256)
        let wrapped = try HomeCrypto.wrapDEK(dek, kek: HomeCrypto.kekFromPRF(prf))
        let objJSON = try JSONEncoder().encode(contents)
        let bytes = try HomeCrypto.sealBlob(objJSON: objJSON, dek: dek,
                                            keys: [credentialID: wrapped])
        return (bytes, dek)
    }

    // ---- write back, preserving every other passkey's wrapped DEK -----------

    /// Re-seal `contents` under the same DEK, keeping the existing wrapped-key
    /// header so every other way in still opens the blob — other passkeys AND
    /// 🤖 the web's per-browser device wraps ("device/<id>" entries, see
    /// home/web/static/devicekey.js): a native writer must never drop an
    /// entry it doesn't own. The typed fields (v, servers, removed) are
    /// overlaid on the existing raw object, so top-level fields this build
    /// doesn't model (the web's `devices` labels, `methods`) survive too.
    /// Read-modify-write sync should still prefer openRawObject/sealRawObject,
    /// which also keeps unknown per-server fields.
    public static func seal(_ contents: Contents, existingEnvelope: Data, dek: SymmetricKey)
        throws -> Data {
        let (keys, _) = try HomeCrypto.unpack(existingEnvelope)
        var raw = (try? openRawObject(existingEnvelope, dek: dek)) ?? [:]
        let typed = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(contents))
                     as? [String: Any]) ?? [:]
        for key in ["v", "servers", "removed"] { raw[key] = typed[key] } // nil removes
        let objJSON = try JSONSerialization.data(withJSONObject: raw)
        return try HomeCrypto.sealBlob(objJSON: objJSON, dek: dek, keys: keys)
    }
}
