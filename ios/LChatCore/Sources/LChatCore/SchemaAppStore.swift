import Foundation
import SwiftUI

// 🤖 The native runtime for one schema-described app thread (To-do, Reminders):
// owns the folded state and the transport, so SchemaAppView can be a pure
// renderer. The data path mirrors the web framework exactly:
//
//   1. seed from the encrypted "apps" snapshot (thread_state — the web writes
//      it; snapshot + newer events ≡ folding all of history),
//   2. fold the thread's decrypted app events newer than the snapshot horizon,
//   3. apply live socket frames as they arrive,
//   4. run actions (emit / schedule / unschedule) over the same wire the web
//      uses — REST POST /api/messages for events, /api/schedule for timers.
//
// Native READS snapshots but never writes them (the web clients keep doing
// that); everything it sends is encrypted under the thread key first, so the
// server keeps seeing only ciphertext.
@MainActor
public final class SchemaAppStore: ObservableObject {
    @Published public private(set) var state: AppJSON
    /// Inline feedback from a failed action (a parse hint) — rendered in
    /// layout, never as a floating toast. Cleared when the composer changes.
    @Published public var hintText: String?
    /// Bumped when a grace window lapses so rows re-partition on time.
    @Published private var graceBeat = 0

    public let schema: AppJSON
    public let appId: String
    let instance: SavedInstance
    let thread: ChatThread
    let myUserId: String
    let key: GroupKey?
    let api: LChatAPI?
    private var socket: ChatSocket?
    private var seededUpTo: Int64 = 0
    private var maxFolded: Int64 = 0
    private var tickerFired = Set<String>()
    private var tickerTimer: Timer?
    private var graceTask: Task<Void, Never>?
    private var started = false
    // Live frames arriving mid-load buffer here: load() publishes a state
    // computed from the pre-live snapshot, so folding them early would be
    // overwritten. All on the main actor, so this is just ordering, not races.
    private var loading = true
    private var pendingLive: [AppJSON] = []
    // Optimistic sends queue behind each other so events reach the server in
    // fold order (the web's ws.send is ordered; parallel POSTs wouldn't be).
    private var sendChain: Task<Void, Never>?

    /// `appId` defaults to the thread's own app (a personal app-thread); a
    /// GROUP thread hosting shared apps passes the picked app explicitly —
    /// same events, same reducer, folded from the group's log instead.
    public init?(instance: SavedInstance, thread: ChatThread, myUserId: String, appId: String? = nil) {
        guard let appId = appId ?? thread.appId, let schema = AppSchemaRegistry.schema(for: appId) else { return nil }
        self.schema = schema
        self.appId = appId
        self.instance = instance
        self.thread = thread
        self.myUserId = myUserId
        self.key = try? GroupKey(base64url: thread.threadKeyB64)
        self.api = instance.baseURL.map { LChatAPI(baseURL: $0, token: instance.deviceToken) }
        self.state = SchemaEngine.initialState(schema)
    }

    public func start() {
        guard !started else { return }
        started = true
        Task { await load() }
        startSocket()
        startTicker()
    }

    public func stop() {
        socket?.stop()
        socket = nil
        tickerTimer?.invalidate()
        tickerTimer = nil
        graceTask?.cancel()
        started = false
    }

    // MARK: load: snapshot seed + history fold

    private func load() async {
        guard let api, let key else { return }
        // Re-entrant, and a pure rebuild from the server's truth (snapshot +
        // newer events ≡ all of history): a failed optimistic send reloads to
        // reconcile, and starting clean is what makes the phantom fold — the
        // event the server never saw — disappear. Live frames buffer again
        // while this pass computes a fresh state.
        loading = true
        seededUpTo = 0
        // Seed from the encrypted snapshot so the list is complete even when
        // old events have fallen out of the message window (1,000 todos work
        // as well as 10 — Memory, apps/README.md).
        let snap = await api.threadState(thread: thread.id, slot: "apps")
        let rows = await api.messages(thread: thread.id, after: 0)
        // The snapshot open + a decrypt/parse/fold per history row is the same
        // work chat's foldPageDetached moved off the main actor — on it, an
        // app-thread with a full window froze the UI on open exactly the way
        // chats used to. Only the publish tail below touches main.
        let schema = self.schema
        let appId = self.appId
        let folded = await Task.detached(priority: .userInitiated) {
            () -> (state: AppJSON, seededUpTo: Int64, maxFolded: Int64) in
            var next = SchemaEngine.initialState(schema)
            var seededUpTo: Int64 = 0
            if let snap, !snap.blob.isEmpty,
               let data = try? key.decryptData(blob: snap.blob),
               let json = AppJSON.parse(data) {
                let seeded = json["states"][appId]
                if case .object = seeded {
                    next = seeded
                    seededUpTo = Int64(SchemaEngine.num(json["upTo"]))
                }
            }
            var maxFolded: Int64 = 0
            for row in rows where row.id > seededUpTo {
                if let event = Self.decryptEvent(key: key, blob: row.blob) {
                    next = SchemaEngine.fold(schema, state: next, event: event)
                    maxFolded = max(maxFolded, row.id)
                }
            }
            return (next, seededUpTo, maxFolded)
        }.value
        seededUpTo = folded.seededUpTo
        maxFolded = max(maxFolded, folded.maxFolded)
        var next = folded.state
        // Anything that arrived live while we were loading folds on top (the
        // fetch may already contain it — reducers are idempotent by id).
        for event in pendingLive {
            next = SchemaEngine.fold(schema, state: next, event: event)
        }
        pendingLive = []
        loading = false
        publish(next)
    }

    private func decryptEvent(_ blob: String) -> AppJSON? {
        guard let key else { return nil }
        return Self.decryptEvent(key: key, blob: blob)
    }

    private nonisolated static func decryptEvent(key: GroupKey, blob: String) -> AppJSON? {
        guard let data = try? key.decryptData(blob: blob),
              let json = AppJSON.parse(data), case .object = json else { return nil }
        // Chat payloads (and anything without a type this schema owns) are not
        // app events; fold() itself ignores unknown types, this just skips the
        // obvious non-events cheaply.
        guard let type = json["type"].stringValue, type != "chat" else { return nil }
        return json
    }

    private func publish(_ next: AppJSON) {
        guard next != state else { return }
        state = next
        scheduleGraceRepaint()
    }

    // MARK: live socket

    private func startSocket() {
        guard let base = instance.baseURL else { return }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { [weak self] frame in
            guard let self else { return }
            guard frame.thread_id == self.thread.id, frame.type == "msg",
                  frame.ephemeral != true, let id = frame.id, let blob = frame.blob else { return }
            guard id > self.seededUpTo else { return }
            if let event = self.decryptEvent(blob) {
                self.maxFolded = max(self.maxFolded, id)
                if self.loading {
                    self.pendingLive.append(event)
                } else {
                    self.publish(SchemaEngine.fold(self.schema, state: self.state, event: event))
                }
            }
        }
        socket?.start()
        self.socket = socket
    }

    // MARK: grace repaint — rows linger then tuck; state never changes, so a
    // lapsed grace window needs an explicit repaint at its expiry.

    private func scheduleGraceRepaint() {
        graceTask?.cancel()
        guard case .object(let p) = schema["partition"],
              let flag = p["flag"]?.stringValue, let atField = p["at"]?.stringValue,
              let graceMs = p["graceMs"].map(SchemaEngine.num) else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let items = state[schema["collection"].stringValue ?? "items"].arrayValue
        let expiries = items.compactMap { item -> Double? in
            guard SchemaEngine.truthy(item[flag]) else { return nil }
            let at = max(SchemaEngine.num(item[atField]), 1)
            let expiry = at + graceMs
            return expiry > now ? expiry : nil
        }
        guard let next = expiries.min() else { return }
        graceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, next - now + 40) * 1_000_000))
            guard !Task.isCancelled else { return }
            // Animated: this publish is what tucks a lapsed row into its
            // collapsible section, and the list should slide, not jump.
            withAnimation(.default) { self?.graceBeat += 1 }
            self?.scheduleGraceRepaint()
        }
    }

    // MARK: ticker (per-item timed rules, e.g. Reminders' offline fallback fire)

    private func startTicker() {
        guard !schema["ticker"].isNull else { return }
        let seconds = max(SchemaEngine.num(schema["ticker"]["seconds"]), 1)
        tickerTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    private func tick() {
        let now = Date().timeIntervalSince1970 * 1000
        let due = SchemaEngine.tickerRules(schema, state: state, now: now, fired: &tickerFired)
        guard !due.isEmpty else { return }
        Task {
            for event in due { _ = await emit(event) }
        }
    }

    // MARK: actions

    public func run(_ name: String, item: AppJSON = .null, input: String = "",
                    extra: [String: AppJSON] = [:]) async {
        _ = await SchemaEngine.runAction(schema, name: name, item: item, input: input,
                                         extra: extra, io: self)
    }
}

// MARK: - the action io: the same wire the web's ctx uses

extension SchemaAppStore: SchemaActionIO {
    /// Stamp the transport fields (web: apps.js emit injects name/ts/uid) and
    /// send the encrypted event as a normal message. Folds OPTIMISTICALLY —
    /// the row appears the instant the gesture lands (the web's socket echo is
    /// near-instant; a REST round-trip is a visible pause) — then queues the
    /// POST. The socket echo re-folds harmlessly (reducers are idempotent by
    /// id); a failed send hints inline and reloads from the server, which
    /// drops the optimistic fold the server never saw.
    public func emit(_ event: AppJSON) async -> Bool {
        guard let key, var obj = event.objectValue, let base = instance.baseURL else { return false }
        obj["name"] = .string(instance.screenName)
        obj["ts"] = .number(Date().timeIntervalSince1970 * 1000)
        if !myUserId.isEmpty { obj["uid"] = .string(myUserId) }
        let stamped = AppJSON.object(obj)
        guard let data = try? JSONSerialization.data(withJSONObject: stamped.anyValue),
              let blob = try? key.encryptData(data) else { return false }
        var comps = URLComponents(url: base.appending(path: "api/messages"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: instance.deviceToken)]
        // Does this event merit a notification? The server can't read the
        // ciphertext, so we answer on the envelope (AppNotify, the twin of the
        // web's eventNotifies) and it skips the push fan-out for the ones that
        // don't — a to-do tick never buzzes anyone's phone. Default: silence,
        // unless the app's schema declared otherwise.
        let notify = AppNotify.merits(event: (stamped.anyValue as? [String: Any]) ?? [:])
        guard let url = comps.url,
              let body = try? JSONSerialization.data(
                  withJSONObject: ["thread_id": thread.id, "blob": blob, "notify": notify]) else { return false }
        publish(SchemaEngine.fold(schema, state: state, event: stamped))
        let prev = sendChain
        // Strong self: a queued send must survive cache eviction of the store.
        sendChain = Task {
            await prev?.value
            await self.post(url: url, body: body, event: stamped)
        }
        return true
    }

    private func post(url: URL, body: Data, event: AppJSON) async {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 300 { return }
        let text = event["text"].stringValue ?? ""
        hint(text.isEmpty
            ? "Couldn't send — check your connection and try again."
            : "Couldn't send “\(text)” — check your connection and try again.")
        await load()
    }

    /// Encrypt a future event now and hand the ciphertext to the server's
    /// scheduler (the web's ctx.schedule). The server learns only (thread,
    /// time); nil = offline fallback, recorded as sid "".
    public func schedule(event: AppJSON, atMs: Double) async -> String? {
        guard let key, let api, var obj = event.objectValue else { return nil }
        obj["name"] = .string(instance.screenName)
        obj["ts"] = .number(Date().timeIntervalSince1970 * 1000)
        if !myUserId.isEmpty { obj["uid"] = .string(myUserId) }
        guard let data = try? JSONSerialization.data(withJSONObject: AppJSON.object(obj).anyValue),
              let blob = try? key.encryptData(data) else { return nil }
        let sec = atMs / 1000
        guard sec.isFinite, sec > 0, sec < 9e18 else { return nil } // Int64-conversion safety, not policy
        return await api.schedule(thread: thread.id, deliverAt: Int64(sec), blob: blob)
    }

    public func unschedule(_ sid: String) async {
        guard !sid.isEmpty else { return }
        await api?.unschedule(sid)
    }

    public func newId() -> String { UUID().uuidString }

    public func parse(kind: String, text: String) -> AppJSON? {
        guard kind == "reminder", let p = ReminderParse.parse(text) else { return nil }
        return .object(["text": .string(p.text), "when": .number(p.when)])
    }

    public func hint(_ text: String) {
        hintText = text
    }
}

// MARK: - cache: keep a thread's store (fold + socket) alive across visits,
// the schema-app mirror of NativeFeedModelCache.

@MainActor
public final class SchemaAppStoreCache {
    public static let shared = SchemaAppStoreCache()

    private struct Entry {
        let store: SchemaAppStore
        let seedKey: String
        var lastUsed = Date()
    }

    private var entries: [String: Entry] = [:]
    private let maxEntries = 4

    public func store(for instance: SavedInstance, thread: ChatThread, myUserId: String,
                      appId: String? = nil) -> SchemaAppStore? {
        let key = instance.id + "|" + thread.id + "|" + (appId ?? thread.appId ?? "")
        if var entry = entries[key], entry.seedKey == thread.threadKeyB64 {
            entry.lastUsed = Date()
            entries[key] = entry
            return entry.store
        }
        entries.removeValue(forKey: key)?.store.stop()
        guard let store = SchemaAppStore(instance: instance, thread: thread, myUserId: myUserId, appId: appId) else { return nil }
        store.start()
        entries[key] = Entry(store: store, seedKey: thread.threadKeyB64)
        while entries.count > maxEntries,
              let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.store.stop()
        }
        return store
    }
}
