import CryptoKit
import Foundation

// 🤖 After a fresh start home holds the old locked list for 30 days
// (home/startfresh.go). A saved key (a passkey) that was used here may be the one
// that opens it, so its spaces come back by themselves: the twin of the web's
// home/web/static/heldlist.js + homeheld.js. A device that still has its own key
// to the old list needs none of this, because it kept its spaces (StartFresh.swift).
//
// The key a passkey derives stays in this process's memory, and goes when it has
// been tried, at sign-out, or with the app. It only ever reads an old list here:
// giving a passkey an entry in the new one takes a "Fix this" (PasskeyEntry.swift).
//
// What this never does:
//   - replace the new list. The spaces are added to the newest saved copy, over
//     the version it was read from, or it starts again.
//   - change a space that's on the new list with its own key, or bring back one
//     removed since.
public enum HeldList {
    /// heldBlobKeep in startfresh.go.
    static let keptMs: Double = 30 * 24 * 60 * 60 * 1000

    // ---- the keys that were used here ------------------------------------------

    private nonisolated(unsafe) static var keys: [String: SymmetricKey] = [:]
    private static let lock = NSLock()

    /// A passkey was used here, and this is what it derives.
    public static func keep(_ credentialID: String, prf: Data) {
        guard !prf.isEmpty else { return }
        keep(credentialID, kek: HomeCrypto.kekFromPRF(prf))
    }
    static func keep(_ credentialID: String, kek: SymmetricKey) { lock.withLock { keys[credentialID] = kek } }
    static func forget() { lock.withLock { keys = [:] } }
    static var kept: [String: SymmetricKey] { lock.withLock { keys } }

    // ---- bringing it back ---------------------------------------------------------

    @MainActor private static var running = false
    @MainActor private static var land: ((HomeVault.Contents) -> Void)?
    private nonisolated(unsafe) static var watching: NSObjectProtocol?

    /// Once, at launch: `land` puts what came back on this device. A sign-in or an
    /// unlock looks by itself, and so does every pull (HomeSync.pull), in case home
    /// was out of reach.
    @MainActor
    public static func watch(_ land: @escaping (HomeVault.Contents) -> Void) {
        self.land = land
        guard watching == nil else { return }
        watching = NotificationCenter.default.addObserver(forName: HomeSessionStore.didChange, object: nil, queue: .main) { _ in
            Task { await look() }
        }
    }

    /// If the spaces are open here and a kept key opens an old list, its spaces
    /// join the new one. A key is dropped once it has been tried. One that couldn't
    /// be, because home was out of reach, is still there next time.
    @MainActor
    public static func look(client: HomeClient = HomeClient()) async {
        guard !running else { return }
        running = true
        defer { running = false }
        while !kept.isEmpty, let session = HomeSessionStore.load(), session.dek != nil {
            let trying = kept
            guard let result = try? await bringBack(trying, session: session, client: client, wanted: {
                HomeSessionStore.load()?.dekB64 == session.dekB64
            }) else { return }
            lock.withLock { for id in trying.keys { keys[id] = nil } }
            if let back = result.contents { land?(back) }
        }
    }

    struct Result { var added = 0; var contents: HomeVault.Contents? }

    /// Throws when home can't be reached, the new list doesn't open with this
    /// session's key, or it kept changing underneath.
    static func bringBack(_ keks: [String: SymmetricKey], session: HomeSession, client: HomeClient,
                          now: Double = Date().timeIntervalSince1970 * 1000,
                          wanted: () -> Bool = { true }) async throws -> Result {
        guard let dek = session.dek else { return Result() }
        var old: [[String: Any]]?
        for _ in 0..<5 {
            guard let fetch = try await client.fetchBlob(token: session.token) else { return Result() }
            let obj = try HomeVault.openRawObject(fetch.bytes, dek: dek)
            guard stillKept(obj, now: now) else { return Result() }
            if old == nil {
                old = spaces(in: try await client.heldLists(token: session.token).compactMap { open($0, with: keks) })
            }
            let (merged, added) = merge(old ?? [], into: obj)
            guard added > 0, wanted() else { return Result() }
            let sealed = try HomeVault.sealRawObject(merged, existingEnvelope: fetch.bytes, dek: dek)
            guard try await client.putBlob(token: session.token, bytes: sealed, ifMatch: fetch.version) != nil else { continue }
            return Result(added: added, contents: try HomeVault.open(sealed, dek: dek))
        }
        throw HomeClientError.network
    }

    /// An old list that one of these passkeys opens. It has an entry for each way
    /// that opened it when it was set aside, so another account's key finds none.
    static func open(_ bytes: Data, with keks: [String: SymmetricKey]) -> [String: Any]? {
        guard let entries = try? HomeCrypto.unpack(bytes).keys else { return nil }
        for (id, kek) in keks {
            if let entry = entries[id], let dek = try? HomeCrypto.unwrapDEK(entry, kek: kek),
               let obj = try? HomeVault.openRawObject(bytes, dek: dek) { return obj }
        }
        return nil
    }

    // ---- the pure rules (lockedout.js heldKept, heldSpaces, mergeHeld) -----------

    static func stillKept(_ obj: [String: Any], now: Double) -> Bool {
        let at = ((obj["fresh"] as? [String: Any])?["at"] as? NSNumber)?.doubleValue ?? 0
        return at > 0 && now - at < keptMs
    }

    /// The spaces in several old lists, newest list first: the newest copy of a
    /// space wins, but one without a key takes the key an older copy has. One that
    /// a newer list says was removed stays removed.
    static func spaces(in lists: [[String: Any]]) -> [[String: Any]] {
        var gone: Set<String> = [], at: [String: Int] = [:], out: [[String: Any]] = []
        for old in lists {
            let servers = old["servers"] as? [[String: Any]] ?? []
            for s in servers {
                guard let url = s["url"] as? String, !gone.contains(url) else { continue }
                if let i = at[url] { out[i] = filledIn(out[i], from: s) } else { at[url] = out.count; out.append(s) }
            }
            // A removal next to an entry for the same space counts for nothing here.
            gone.formUnion(urls(old["removed"]).subtracting(urls(servers)))
        }
        return out
    }

    /// What the person has now wins: a space they rejoined keeps its new
    /// membership, one they removed since stays removed, and one the new list has
    /// only the address of gets its key back, where and as it is. Home deletes the
    /// old list, so a key left there is lost. `added` counts both kinds.
    static func merge(_ old: [[String: Any]], into obj: [String: Any]) -> (obj: [String: Any], added: Int) {
        var servers = obj["servers"] as? [[String: Any]] ?? [], added = 0
        let have = urls(servers).union(urls(obj["removed"]))
        for held in old {
            guard let url = held["url"] as? String else { continue }
            if let i = servers.firstIndex(where: { $0["url"] as? String == url }) {
                guard !hasKey(servers[i]), hasKey(held) else { continue }
                servers[i] = filledIn(servers[i], from: held)
            } else if !have.contains(url) {
                servers.append(held)
            } else { continue }
            added += 1
        }
        guard added > 0 else { return (obj, 0) }
        var next = obj
        next["servers"] = servers
        return (next, added)
    }

    private static func urls(_ list: Any?) -> Set<String> {
        Set((list as? [[String: Any]] ?? []).compactMap { $0["url"] as? String })
    }

    // ---- an entry without a key never hides one that has it (savedmerge.js) -----

    static func hasKey(_ entry: [String: Any]) -> Bool {
        let c = entry["credentials"] as? [String: Any]
        return [c?["token"], c?["userPriv"]].allSatisfy { ($0 as? String)?.isEmpty == false }
    }

    /// `entry` as the person has it, with the key an older copy of the same space
    /// holds. Its name, star and archive stay its own, and a space that has its key
    /// is done with its setup link.
    static func filledIn(_ entry: [String: Any], from older: [String: Any]) -> [String: Any] {
        guard !hasKey(entry), hasKey(older) else { return entry }
        var out = entry.merging(older) { _, theirs in theirs }
        for flag in ["starred", "archived"] { out[flag] = entry[flag] as? Bool == true ? true : nil }
        for done in ["setup", "setupAt"] { out[done] = nil }
        if let name = realName(entry) ?? realName(older) { out["name"] = name }
        return out
    }

    /// Older lists saved the address as the name of a space that had none.
    private static func realName(_ entry: [String: Any]) -> String? {
        guard let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              let at = (entry["url"] as? String).flatMap(URLComponents.init(string:)), let host = at.host,
              name != host + (at.port.map { ":\($0)" } ?? "") else { return nil }
        return name
    }
}

extension HomeClient {
    /// GET /api/blob/held: this account's old lists, newest first, still locked.
    func heldLists(token: String) async throws -> [Data] {
        var req = URLRequest(url: base.appending(path: "/api/blob/held"))
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.ensureOK(resp, data)
        struct R: Decodable { struct Held: Decodable { let blob: String }; let held: [Held]? }
        return try JSONDecoder().decode(R.self, from: data).held?.compactMap { Data(base64urlEncoded: $0.blob) } ?? []
    }
}
