import Foundation
import SQLite3

// 🤖 The local message store: every message decrypted ONCE, in the background,
// at ingest — then the UI reads plaintext rows with indexed queries and the
// main thread never touches crypto again. Also the foundation search stands on
// (FTS5 rides along from day one).
//
// E2E posture (deliberate, documented like the unfurl exception): the SERVER
// still only ever sees ciphertext — this database lives on the device, which
// already holds the keys in its Keychain. The file is OS-protected
// (complete-until-first-auth, so the store works after unlock exactly like the
// keys) and EXCLUDED FROM BACKUPS, so plaintext never leaves the device inside
// an iCloud/iTunes backup.
//
// An actor over a serial connection: all statements run off the main actor by
// construction. sqlite3 is compiled in on both platforms — the same engine the
// server itself runs on, fittingly.
public actor MessageStore {
    public static let shared = MessageStore()

    public struct StoredMessage: Sendable {
        public let id: Int64
        public let at: Int64
        public let edited: Bool
        public let reactions: [Reaction]
        public let payload: MessagePayload

        public init(id: Int64, at: Int64, edited: Bool,
                    reactions: [Reaction], payload: MessagePayload) {
            self.id = id
            self.at = at
            self.edited = edited
            self.reactions = reactions
            self.payload = payload
        }
    }

    private var db: OpaquePointer?
    // The suspension gate (see suspend()): while down, every op no-ops
    // instead of lazily reopening — a reopen while backgrounded is the
    // 0xdead10cc kill the close exists to prevent.
    private var suspended = false

    // The App Group container, so the notification extension can ingest a
    // pushed message into the SAME store the app reads (still on-device,
    // OS-protected, never backed up). Falls back to Application Support where
    // no group container exists (ad-hoc dev signing without the entitlement).
    private static let appGroupID = "group.com.elevenmessenger.messenger"

    private func storeDir() -> URL {
        let fm = FileManager.default
        let fallback = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("lchat", isDirectory: true)
        // Prefer the shared group container. On a sandboxed app that lacks the
        // App Group entitlement, `containerURL` can still hand back a path the
        // sandbox then refuses to create — so we don't trust the URL alone,
        // we confirm the directory actually exists after trying to create it.
        // If it doesn't, fall back to Application Support rather than let every
        // store op fail on a dead handle (which reads as "search finds nothing"
        // while the network-backed feed still renders — #1121).
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) {
            let dir = group.appendingPathComponent("lchat", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // Existence isn't proof either: an unentitled process (a dev test
            // runner, say) can SEE another group's container on macOS 15+ but
            // every write inside is denied — sqlite reports SQLITE_AUTH and
            // the dead handle reads as "search finds nothing" again. Probe
            // with a real write before trusting the path.
            if fm.fileExists(atPath: dir.path), canWrite(in: dir) {
                // One-time migration from the pre-group location: move the db
                // (and its WAL sidecars) so existing history survives the path
                // change.
                let old = fallback.appendingPathComponent("messages.db")
                let new = dir.appendingPathComponent("messages.db")
                if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) {
                    for suffix in ["", "-wal", "-shm"] {
                        try? fm.moveItem(at: URL(fileURLWithPath: old.path + suffix),
                                         to: URL(fileURLWithPath: new.path + suffix))
                    }
                }
                return dir
            }
        }
        // No usable group container — make sure the fallback exists before we
        // hand it back, so open() can create the db there.
        try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    private func canWrite(in dir: URL) -> Bool {
        let probe = dir.appendingPathComponent(".writable")
        guard FileManager.default.createFile(atPath: probe.path, contents: nil) else {
            return false
        }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    private func open() -> OpaquePointer? {
        if suspended { return nil }
        if let db { return db }
        let dir = storeDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var url = dir.appendingPathComponent("messages.db")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, let handle else { return nil }
        exec(handle, "PRAGMA journal_mode=WAL")
        exec(handle, "PRAGMA synchronous=NORMAL")
        // Two processes share this file now (app + NSE); wait out the other's
        // write instead of failing with SQLITE_BUSY.
        exec(handle, "PRAGMA busy_timeout=3000")
        exec(handle, """
            CREATE TABLE IF NOT EXISTS messages(
              instance TEXT NOT NULL,
              thread   TEXT NOT NULL,
              id       INTEGER NOT NULL,
              at       INTEGER NOT NULL,
              edited   INTEGER NOT NULL DEFAULT 0,
              reactions TEXT NOT NULL DEFAULT '[]',
              payload  TEXT NOT NULL,
              PRIMARY KEY(instance, thread, id)
            )
            """)
        exec(handle, "CREATE INDEX IF NOT EXISTS idx_messages_at ON messages(instance, thread, at, id)")
        migrateSearchIndex(handle)
        // Where each thread's full-history backfill has reached (#584): the
        // oldest fetched id, and whether the walk hit the beginning. Additive,
        // like every migration here.
        exec(handle, """
            CREATE TABLE IF NOT EXISTS backfill(
              instance TEXT NOT NULL,
              thread   TEXT NOT NULL,
              oldest   INTEGER NOT NULL DEFAULT 0,
              complete INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY(instance, thread)
            )
            """)
        // What's IN each shared photo (ImageSearchIndex): Vision's scene labels
        // + recognised text, per blob, so the media view can search photos by
        // content. Derived plaintext — it lives here, in the protected store
        // beside the decrypted payloads it came from, and never on a server.
        // `ver` is the indexer's recipe version, so a smarter pass can re-do
        // only the rows an older one produced.
        exec(handle, """
            CREATE TABLE IF NOT EXISTS image_index(
              instance TEXT NOT NULL,
              blob     TEXT NOT NULL,
              labels   TEXT NOT NULL DEFAULT '',
              text     TEXT NOT NULL DEFAULT '',
              ver      INTEGER NOT NULL DEFAULT 1,
              PRIMARY KEY(instance, blob)
            )
            """)
        // Never in a backup; protected at rest like the keys.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        db = handle
        return handle
    }

    private func exec(_ handle: OpaquePointer, _ sql: String) {
        sqlite3_exec(handle, sql, nil, nil, nil)
    }

    /// The FTS table, keyed by the messages row's rowid. The original shape
    /// carried instance/thread/msgid as UNINDEXED fts5 columns and deleted by
    /// matching them — which fts5 can only answer with a scan of the whole
    /// index, per message, per fold. That cost grew with the store until a
    /// page write could straddle backgrounding (the Aug 2026 0xdead10cc
    /// recurrence — see suspend()). user_version 1 re-keys the table by
    /// rowid so index upkeep is an O(log n) lookup, rebuilding it once from
    /// the messages we already hold.
    private func migrateSearchIndex(_ handle: OpaquePointer) {
        var version: Int32 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int(stmt, 0)
        }
        sqlite3_finalize(stmt)
        guard version < 1 else { return }
        exec(handle, "DROP TABLE IF EXISTS messages_fts")
        exec(handle, "CREATE VIRTUAL TABLE messages_fts USING fts5(text)")
        exec(handle, """
            INSERT INTO messages_fts(rowid, text)
            SELECT rowid, json_extract(payload, '$.text') FROM messages
            WHERE json_extract(payload, '$.text') IS NOT NULL
              AND json_extract(payload, '$.text') <> ''
            """)
        exec(handle, "PRAGMA user_version=1")
    }

    /// Close the connection AND gate reopens until resume(). Holding a file
    /// lock in a shared (app-group) container while suspended is the
    /// 0xdead10cc RunningBoard kill. Round one (26–28 Jul 2026): the app
    /// suspended mid-write (or mid-3s busy_timeout wait on the NSE's write
    /// lock); closing on background fixed those. Round two (2–5 Aug 2026):
    /// a detached page-fold upsert landing AFTER the close simply reopened
    /// via open() and died holding the lock mid-sqlite3_step — hence the
    /// gate. Every legitimate window brackets itself with resume(): the iOS
    /// app on scenePhase .active, Background App Refresh at the start of
    /// its pass, the NSE at the start of each ingest. Anything outside a
    /// bracket no-ops, which is safe — the store is a cache, and the next
    /// fold rewrites whatever a dropped straggler would have written.
    public func suspend() {
        suspended = true
        guard let db else { return }
        sqlite3_close(db)
        self.db = nil
    }

    /// Lift the suspension gate; the connection itself reopens lazily on
    /// the next op.
    public func resume() { suspended = false }

    // ---- ingest -------------------------------------------------------------

    /// Upsert a decrypted batch (history page or a single live frame). Existing
    /// rows keep their reactions/edited unless the new row carries fresher ones
    /// (live echoes arrive bare — the same merge rule the in-memory fold used).
    public func upsert(instance: String, thread: String, _ batch: [StoredMessage]) {
        guard let handle = open(), !batch.isEmpty else { return }
        exec(handle, "BEGIN")
        defer { exec(handle, "COMMIT") }
        let sql = """
            INSERT INTO messages(instance, thread, id, at, edited, reactions, payload)
            VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(instance, thread, id) DO UPDATE SET
              at=excluded.at,
              edited=CASE WHEN excluded.edited=1 THEN 1 ELSE messages.edited END,
              reactions=CASE WHEN excluded.reactions='[]' THEN messages.reactions ELSE excluded.reactions END,
              payload=excluded.payload
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        let enc = JSONEncoder()
        for m in batch {
            sqlite3_reset(stmt)
            bind(stmt, 1, instance)
            bind(stmt, 2, thread)
            sqlite3_bind_int64(stmt, 3, m.id)
            sqlite3_bind_int64(stmt, 4, m.at)
            sqlite3_bind_int(stmt, 5, m.edited ? 1 : 0)
            bind(stmt, 6, (try? enc.encode(m.reactions)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]")
            bind(stmt, 7, (try? enc.encode(m.payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
            sqlite3_step(stmt)
            indexText(handle, instance: instance, thread: thread, id: m.id, text: m.payload.text ?? "")
        }
    }

    public func updateReactions(instance: String, thread: String, id: Int64, _ reactions: [Reaction]) {
        guard let handle = open() else { return }
        let json = (try? JSONEncoder().encode(reactions))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        run(handle, "UPDATE messages SET reactions=? WHERE instance=? AND thread=? AND id=?") {
            bind($0, 1, json); bind($0, 2, instance); bind($0, 3, thread)
            sqlite3_bind_int64($0, 4, id)
        }
    }

    // ---- full-history backfill (#584) ---------------------------------------

    /// Where a thread's backwards walk has reached. (0, false) = never started.
    public func backfillMark(instance: String, thread: String) -> (oldest: Int64, complete: Bool) {
        guard let handle = open() else { return (0, false) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle,
            "SELECT oldest, complete FROM backfill WHERE instance=? AND thread=?",
            -1, &stmt, nil) == SQLITE_OK else { return (0, false) }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        bind(stmt, 2, thread)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, false) }
        return (sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1) == 1)
    }

    public func setBackfillMark(instance: String, thread: String, oldest: Int64, complete: Bool) {
        guard let handle = open() else { return }
        run(handle, """
            INSERT INTO backfill(instance, thread, oldest, complete) VALUES(?,?,?,?)
            ON CONFLICT(instance, thread) DO UPDATE SET oldest=excluded.oldest, complete=excluded.complete
            """) {
            bind($0, 1, instance); bind($0, 2, thread)
            sqlite3_bind_int64($0, 3, oldest); sqlite3_bind_int64($0, 4, complete ? 1 : 0)
        }
    }

    /// The lowest stored id for a thread — where a first walk starts from.
    /// 0 when nothing is stored yet.
    public func oldestStoredId(instance: String, thread: String) -> Int64 {
        guard let handle = open() else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle,
            "SELECT id FROM messages WHERE instance=? AND thread=? ORDER BY id ASC LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        bind(stmt, 2, thread)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    public func delete(instance: String, thread: String, id: Int64) {
        guard let handle = open() else { return }
        // FTS row first — its key is the messages row's rowid.
        run(handle, """
            DELETE FROM messages_fts WHERE rowid=
              (SELECT rowid FROM messages WHERE instance=? AND thread=? AND id=?)
            """) {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
        }
        run(handle, "DELETE FROM messages WHERE instance=? AND thread=? AND id=?") {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
        }
    }

    /// Upkeep is keyed by the messages row's rowid (see migrateSearchIndex)
    /// — always called with the messages row already upserted.
    private func indexText(_ handle: OpaquePointer, instance: String, thread: String,
                           id: Int64, text: String) {
        run(handle, """
            DELETE FROM messages_fts WHERE rowid=
              (SELECT rowid FROM messages WHERE instance=? AND thread=? AND id=?)
            """) {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
        }
        guard !text.isEmpty else { return }
        run(handle, """
            INSERT INTO messages_fts(rowid, text) VALUES(
              (SELECT rowid FROM messages WHERE instance=? AND thread=? AND id=?), ?)
            """) {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
            bind($0, 4, text)
        }
    }

    // ---- reads --------------------------------------------------------------

    /// The newest `limit` messages of a thread (ascending) — the instant open.
    public func page(instance: String, thread: String, before: Int64? = nil,
                     limit: Int = 200) -> [StoredMessage] {
        guard let handle = open() else { return [] }
        var sql = "SELECT id, at, edited, reactions, payload FROM messages WHERE instance=? AND thread=?"
        if before != nil { sql += " AND id < ?" }
        sql += " ORDER BY id DESC LIMIT \(limit)"
        var out: [StoredMessage] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        bind(stmt, 2, thread)
        if let before { sqlite3_bind_int64(stmt, 3, before) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let m = readRow(stmt) { out.append(m) }
        }
        return out.reversed()
    }

    /// Everything stored for a thread, newest first — the Media/Links/Docs
    /// extraction sweep. The cap mirrors the web store's allMessages 50k
    /// watermark (spec § Edge cases: huge threads inherit the documented gap).
    public func allMessages(instance: String, thread: String,
                            limit: Int = 50_000) -> [StoredMessage] {
        guard let handle = open() else { return [] }
        var out: [StoredMessage] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle,
            "SELECT id, at, edited, reactions, payload FROM messages WHERE instance=? AND thread=? ORDER BY id DESC LIMIT \(limit)",
            -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        bind(stmt, 2, thread)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let m = readRow(stmt) { out.append(m) }
        }
        return out
    }

    /// The newest stored message's (id, at) for a thread — the incremental-sync
    /// watermark background refresh and the NSE-ingest catch-up key off. (0, 0)
    /// when nothing is stored yet.
    public func latest(instance: String, thread: String) -> (id: Int64, at: Int64) {
        guard let handle = open() else { return (0, 0) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle,
            "SELECT id, at FROM messages WHERE instance=? AND thread=? ORDER BY id DESC LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return (0, 0) }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        bind(stmt, 2, thread)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0) }
        return (sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1))
    }

    /// Full-text search across an instance (newest first).
    public func search(instance: String, query: String, limit: Int = 50)
        -> [(thread: String, message: StoredMessage)] {
        guard let handle = open(), !query.isEmpty else { return [] }
        let sql = """
            SELECT m.thread, m.id, m.at, m.edited, m.reactions, m.payload
            FROM messages_fts f JOIN messages m ON m.rowid=f.rowid
            WHERE messages_fts MATCH ? AND m.instance=?
            ORDER BY m.id DESC LIMIT \(limit)
            """
        var out: [(String, StoredMessage)] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, query)
        bind(stmt, 2, instance)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let thread = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            if let m = readRow(stmt, offset: 1) { out.append((thread, m)) }
        }
        return out
    }

    /// Leaving a group drops its local history, search entries and backfill
    /// cursor without affecting other chats in the space.
    public func clear(instance: String, thread: String) {
        guard let handle = open() else { return }
        run(handle, """
            DELETE FROM messages_fts WHERE rowid IN
              (SELECT rowid FROM messages WHERE instance=? AND thread=?)
            """) { bind($0, 1, instance); bind($0, 2, thread) }
        run(handle, "DELETE FROM messages WHERE instance=? AND thread=?") {
            bind($0, 1, instance); bind($0, 2, thread)
        }
        run(handle, "DELETE FROM backfill WHERE instance=? AND thread=?") {
            bind($0, 1, instance); bind($0, 2, thread)
        }
    }

    /// Wipe an instance's rows (sign-out).
    public func clear(instance: String) {
        guard let handle = open() else { return }
        // FTS rows first — keyed by the messages rowids about to go.
        run(handle, """
            DELETE FROM messages_fts WHERE rowid IN
              (SELECT rowid FROM messages WHERE instance=?)
            """) { bind($0, 1, instance) }
        run(handle, "DELETE FROM messages WHERE instance=?") { bind($0, 1, instance) }
        run(handle, "DELETE FROM image_index WHERE instance=?") { bind($0, 1, instance) }
    }

    // ---- image index (ImageSearchIndex) --------------------------------------

    public struct ImageIndexRow: Sendable {
        public let labels: [String]
        public let text: String
        /// How far the indexer got with this photo (ImageSearchIndex's pass
        /// versions): labels-only rows are usable and get their text later.
        public let ver: Int
        public init(labels: [String], text: String, ver: Int = 1) {
            self.labels = labels
            self.text = text
            self.ver = ver
        }
    }

    /// Every indexed photo for an instance, by blob id — one read at open,
    /// held in memory by the index (a thread's photos are a subset).
    public func imageIndex(instance: String, minVersion: Int = 1) -> [String: ImageIndexRow] {
        guard let handle = open() else { return [:] }
        var out: [String: ImageIndexRow] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle,
            "SELECT blob, labels, text, ver FROM image_index WHERE instance=? AND ver>=?",
            -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        sqlite3_bind_int64(stmt, 2, Int64(minVersion))
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blob = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            let labels = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let text = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            out[blob] = ImageIndexRow(labels: labels.split(separator: "\n").map(String.init), text: text,
                                      ver: Int(sqlite3_column_int64(stmt, 3)))
        }
        return out
    }

    public func setImageIndex(instance: String, blob: String, row: ImageIndexRow) {
        guard let handle = open() else { return }
        run(handle, """
            INSERT INTO image_index(instance, blob, labels, text, ver) VALUES(?,?,?,?,?)
            ON CONFLICT(instance, blob) DO UPDATE SET labels=excluded.labels, text=excluded.text, ver=excluded.ver
            """) {
            bind($0, 1, instance); bind($0, 2, blob)
            bind($0, 3, row.labels.joined(separator: "\n")); bind($0, 4, row.text)
            sqlite3_bind_int64($0, 5, Int64(row.ver))
        }
    }

    // ---- plumbing -----------------------------------------------------------

    private func readRow(_ stmt: OpaquePointer?, offset: Int32 = 0) -> StoredMessage? {
        let dec = JSONDecoder()
        guard let payloadText = sqlite3_column_text(stmt, offset + 4)
            .map({ String(cString: $0) }),
              let payload = try? dec.decode(MessagePayload.self, from: Data(payloadText.utf8))
        else { return nil }
        let reactions = sqlite3_column_text(stmt, offset + 3)
            .map { String(cString: $0) }
            .flatMap { try? dec.decode([Reaction].self, from: Data($0.utf8)) } ?? []
        return StoredMessage(id: sqlite3_column_int64(stmt, offset + 0),
                             at: sqlite3_column_int64(stmt, offset + 1),
                             edited: sqlite3_column_int(stmt, offset + 2) == 1,
                             reactions: reactions,
                             payload: payload)
    }

    private func run(_ handle: OpaquePointer, _ sql: String,
                     _ bindings: (OpaquePointer?) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindings(stmt)
        sqlite3_step(stmt)
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1,
                          unsafeBitCast(-1, to: sqlite3_destructor_type.self)) // SQLITE_TRANSIENT
    }
}
