import Foundation

// 🤖 Background message sync: pull what's new for every joined instance and
// file it — decrypted — into the local store (MessageStore), entirely off the
// main thread. Driven by iOS Background App Refresh (BGAppRefreshTask in the
// app target); the Mac doesn't need it (its sockets are live while it runs).
//
// This is the same ingest path the feed and the NSE use: fetch ciphertext,
// unwrap the thread key natively, decrypt once, upsert by (instance, thread,
// id). Idempotent by construction, so overlapping with a live app session or
// an NSE ingest is harmless.
public enum BackgroundSync {
    /// Threads synced per instance per pass, newest activity first — bounds
    /// the pass to the BG-task budget (~30s); anything missed catches up on
    /// the next pass or the next app open.
    public static let maxThreadsPerInstance = 20

    /// Sync every instance. Returns the number of new messages stored.
    /// Cooperatively cancellable (the BG task's expiration handler cancels).
    @discardableResult
    public static func run(instances: [SavedInstance]) async -> Int {
        var stored = 0
        for inst in instances {
            if Task.isCancelled { break }
            stored += await sync(inst)
        }
        return stored
    }

    private static func sync(_ inst: SavedInstance) async -> Int {
        guard let base = inst.baseURL else { return 0 }
        let api = LChatAPI(baseURL: base, token: inst.deviceToken)
        let threads = await api.threads()
            .sorted { ($0.last_at ?? 0) > ($1.last_at ?? 0) }
            .prefix(maxThreadsPerInstance)
        var stored = 0
        for t in threads {
            if Task.isCancelled { break }
            guard let wrapped = t.wrapped, !wrapped.isEmpty,
                  let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: inst.userPriv),
                  let key = try? GroupKey(rawKey: raw) else { continue }
            let local = await MessageStore.shared.latest(instance: inst.id, thread: t.id)
            // Nothing newer than what we hold — skip the messages round-trip.
            if local.at > 0, (t.last_at ?? 0) <= local.at { continue }
            let rows = await api.messages(thread: t.id, after: local.id)
            guard !rows.isEmpty else { continue }
            // Deletes that happened while the app was suspended arrive as
            // tombstone rows (#582) — drop the targets from the store (and
            // its FTS index) before filing the page's real messages.
            for id in ChatFeedModel.tombstoneEvictions(rows) {
                await MessageStore.shared.delete(instance: inst.id, thread: t.id, id: id)
            }
            let batch: [MessageStore.StoredMessage] = rows.compactMap { row in
                guard (row.tombstone_of ?? 0) <= 0 else { return nil }
                guard let p = ChatFeedModel.renderable(row.blob, key: key,
                                                       group: t.kind == "group") else { return nil }
                // Reactions are encrypted events now — rows carry no tally;
                // the feed derives it by folding the events on load.
                return .init(id: row.id, at: row.created_at,
                             edited: (row.edited_at ?? 0) > 0,
                             reactions: [], payload: p)
            }
            guard !batch.isEmpty else { continue }
            await MessageStore.shared.upsert(instance: inst.id, thread: t.id, batch)
            stored += batch.count
        }
        return stored
    }
}
