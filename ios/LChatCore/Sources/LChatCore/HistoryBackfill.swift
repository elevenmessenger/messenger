import Foundation

// 🤖 Full-history backfill into the local store (#584) — the native twin of the
// web's runBackfill (#457): page each chat's history backwards with the
// server's `before` cursor, decrypting rows once and filing them into
// MessageStore, persisting an oldest-fetched watermark per thread so an
// interrupted walk RESUMES rather than restarts. A thread that reaches its
// beginning (an empty page) is marked complete and never re-walked — the
// ordinary forward sync keeps coverage total from then on.
//
// User-triggered from search ("Search earlier messages…"), never automatic:
// full history is a deliberate download, not a background surprise. One
// runner instance drives both the iOS thread-list search and the Mac header
// search; views observe `progress` for the #228 time machine ("Searching back
// to March 2025…") and call cancel() for Stop — the watermark survives, so
// stopping costs nothing.
@MainActor
public final class HistoryBackfill: ObservableObject {
    @Published public private(set) var running = false
    @Published public private(set) var progress: String?
    /// Bumps once per filed page — search UIs re-run their query on it, so
    /// hits stream in while the walk digs.
    @Published public private(set) var pageTick = 0
    /// Instances whose every chat completed — the trigger hides for them.
    @Published public private(set) var completed: Set<String> = []

    private var task: Task<Void, Never>?

    public init() {}

    /// Pure cursor rule (mirrors the web's backfillCursor; unit-tested):
    /// nil = the thread is complete, nothing to do; 0 = nothing stored yet,
    /// seed the recent page first; otherwise the `before` cursor to resume at.
    nonisolated public static func cursor(markOldest: Int64, markComplete: Bool,
                                          oldestStored: Int64) -> Int64? {
        if markComplete { return nil }
        if markOldest > 0 { return markOldest }
        return oldestStored
    }

    public func start(instance: SavedInstance) {
        guard !running, task == nil else { return } // one walk at a time
        running = true
        progress = "Searching…"
        task = Task { [weak self] in
            await self?.walkInstance(instance)
            await MainActor.run {
                self?.running = false
                self?.progress = nil
                self?.task = nil
            }
        }
    }

    /// Walk ONE thread's history — the Media/Links/Docs screen's auto-complete
    /// (spec § Completeness). Same resumable marks as the search walk, so
    /// either feature finishing the walk finishes it for both. The key is the
    /// caller's already-unwrapped copy (ChatThread.threadKeyB64), so this
    /// works from a screen that never saw the wrapped blob.
    public func start(instance: SavedInstance, threadID: String, threadKind: String,
                      threadKeyB64: String) {
        guard !running, task == nil else { return }
        guard let base = instance.baseURL,
              let raw = Data(base64urlEncoded: threadKeyB64),
              let key = try? GroupKey(rawKey: raw) else { return }
        running = true
        loadingLabel = true
        progress = "Loading earlier messages…"
        let api = LChatAPI(baseURL: base, token: instance.deviceToken)
        task = Task { [weak self] in
            _ = await self?.walkThread(inst: instance, api: api,
                                       threadID: threadID, kind: threadKind, key: key)
            await MainActor.run {
                self?.running = false
                self?.progress = nil
                self?.task = nil
                self?.loadingLabel = false
            }
        }
    }

    // The single-thread walk narrates "Loading earlier messages…" (it loads
    // the chat's history, not a search); the instance walk keeps "Searching".
    private var loadingLabel = false

    public func cancel() {
        task?.cancel()
    }

    private func walkInstance(_ inst: SavedInstance) async {
        guard let base = inst.baseURL else { return }
        let api = LChatAPI(baseURL: base, token: inst.deviceToken)
        var sawIncomplete = false
        for t in await api.threads() {
            if Task.isCancelled { break }
            // Chats only — app-threads' logs are bounded and load whole already.
            guard t.kind == "group" || t.kind == "dm",
                  let wrapped = t.wrapped, !wrapped.isEmpty,
                  let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: inst.userPriv),
                  let key = try? GroupKey(rawKey: raw) else { continue }
            let done = await walkThread(inst: inst, api: api,
                                        threadID: t.id, kind: t.kind, key: key)
            if !done { sawIncomplete = true }
        }
        if !Task.isCancelled, !sawIncomplete {
            _ = await MainActor.run { completed.insert(inst.id) }
        }
    }

    /// Walk one thread to its beginning (or cancellation). Returns whether the
    /// thread is complete.
    private func walkThread(inst: SavedInstance, api: LChatAPI,
                            threadID: String, kind: String, key: GroupKey) async -> Bool {
        let mark = await MessageStore.shared.backfillMark(instance: inst.id, thread: threadID)
        let oldestStored = await MessageStore.shared.oldestStoredId(instance: inst.id, thread: threadID)
        guard var cursor = Self.cursor(markOldest: mark.oldest, markComplete: mark.complete,
                                       oldestStored: oldestStored) else { return true }
        if cursor == 0 {
            // Empty store for this thread: seed the recent window for a cursor.
            let rows = await api.messages(thread: threadID, after: 0)
            guard let first = rows.first else {
                // No history at all — trivially complete.
                await MessageStore.shared.setBackfillMark(instance: inst.id, thread: threadID,
                                                          oldest: 0, complete: true)
                return true
            }
            await file(rows, inst: inst, threadID: threadID, kind: kind, key: key)
            cursor = first.id
            await MessageStore.shared.setBackfillMark(instance: inst.id, thread: threadID,
                                                      oldest: cursor, complete: false)
        }
        while !Task.isCancelled {
            let rows = await api.messagesBefore(thread: threadID, before: cursor)
            guard let first = rows.first else {
                await MessageStore.shared.setBackfillMark(instance: inst.id, thread: threadID,
                                                          oldest: cursor, complete: true)
                return true
            }
            await file(rows, inst: inst, threadID: threadID, kind: kind, key: key)
            cursor = first.id
            await MessageStore.shared.setBackfillMark(instance: inst.id, thread: threadID,
                                                      oldest: cursor, complete: false)
            await MainActor.run {
                self.progress = Self.progressLabel(first.created_at, loading: self.loadingLabel)
                self.pageTick += 1
            }
        }
        return false
    }

    /// Decrypt + file one page — BackgroundSync's recipe: tombstones evict
    /// their targets (#582), renderable rows upsert (decrypted once, here).
    private func file(_ rows: [ServerMessage], inst: SavedInstance,
                      threadID: String, kind: String, key: GroupKey) async {
        for id in ChatFeedModel.tombstoneEvictions(rows) {
            await MessageStore.shared.delete(instance: inst.id, thread: threadID, id: id)
        }
        let batch: [MessageStore.StoredMessage] = rows.compactMap { row -> MessageStore.StoredMessage? in
            guard (row.tombstone_of ?? 0) <= 0 else { return nil }
            guard let p = ChatFeedModel.renderable(row.blob, key: key,
                                                   group: kind == "group") else { return nil }
            return .init(id: row.id, at: row.created_at,
                         edited: (row.edited_at ?? 0) > 0,
                         reactions: [], payload: p)
        }
        guard !batch.isEmpty else { return }
        await MessageStore.shared.upsert(instance: inst.id, thread: threadID, batch)
    }

    /// "Searching back to March 2025…" — how deep the time machine has dug —
    /// or the media screen's "Loading earlier messages… back to March 2025".
    nonisolated static func progressLabel(_ unixSecs: Int64, loading: Bool = false) -> String {
        guard unixSecs > 0 else { return loading ? "Loading earlier messages…" : "Searching…" }
        let f = DateFormatter()
        f.dateFormat = "MMMM yyyy"
        let month = f.string(from: Date(timeIntervalSince1970: TimeInterval(unixSecs)))
        return loading ? "Loading earlier messages… back to \(month)" : "Searching back to \(month)…"
    }
}
