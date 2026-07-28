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
            if fm.fileExists(atPath: dir.path) {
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

    private func open() -> OpaquePointer? {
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
        exec(handle, """
            CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts
            USING fts5(text, instance UNINDEXED, thread UNINDEXED, msgid UNINDEXED)
            """)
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

    /// Close the connection so nothing spans suspension. Holding a file lock
    /// in a shared (app-group) container while suspended is the 0xdead10cc
    /// RunningBoard kill — four of them on a daily-driver phone 26–28 Jul
    /// 2026: the app suspended mid-write (or mid-3s busy_timeout wait on the
    /// NSE's write lock) and the system executed it. Called when the iOS app
    /// backgrounds, when a Background App Refresh pass ends, and after the
    /// NSE's per-push ingest; every op reopens lazily via open(), so this is
    /// pure lock hygiene — actor serialization means no in-flight statement
    /// can be interrupted (statements are prepared and finalized per call).
    public func suspend() {
        guard let db else { return }
        sqlite3_close(db)
        self.db = nil
    }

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
        run(handle, "DELETE FROM messages WHERE instance=? AND thread=? AND id=?") {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
        }
        run(handle, "DELETE FROM messages_fts WHERE instance=? AND thread=? AND msgid=?") {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
        }
    }

    private func indexText(_ handle: OpaquePointer, instance: String, thread: String,
                           id: Int64, text: String) {
        run(handle, "DELETE FROM messages_fts WHERE instance=? AND thread=? AND msgid=?") {
            bind($0, 1, instance); bind($0, 2, thread); sqlite3_bind_int64($0, 3, id)
        }
        guard !text.isEmpty else { return }
        run(handle, "INSERT INTO messages_fts(text, instance, thread, msgid) VALUES(?,?,?,?)") {
            bind($0, 1, text); bind($0, 2, instance); bind($0, 3, thread)
            sqlite3_bind_int64($0, 4, id)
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
            FROM messages_fts f JOIN messages m
              ON m.instance=f.instance AND m.thread=f.thread AND m.id=f.msgid
            WHERE f.instance=? AND messages_fts MATCH ?
            ORDER BY m.id DESC LIMIT \(limit)
            """
        var out: [(String, StoredMessage)] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, instance)
        bind(stmt, 2, query)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let thread = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            if let m = readRow(stmt, offset: 1) { out.append((thread, m)) }
        }
        return out
    }

    /// Wipe an instance's rows (sign-out).
    public func clear(instance: String) {
        guard let handle = open() else { return }
        run(handle, "DELETE FROM messages WHERE instance=?") { bind($0, 1, instance) }
        run(handle, "DELETE FROM messages_fts WHERE instance=?") { bind($0, 1, instance) }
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
