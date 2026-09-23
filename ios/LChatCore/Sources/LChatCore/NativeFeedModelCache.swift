
import Foundation

// Keeps each thread's ChatFeedModel alive after you leave the chat — its
// folded messages AND its live socket — so switching back renders instantly
// with zero flash, and NativeChatView prewarms the top chats after a thread-
// list load. The native mirror of FeedWebCache (which parks whole webviews;
// models are far lighter). Same reuse rule: a re-wrapped thread key means a
// stale park, rebuild.
@MainActor
public final class NativeFeedModelCache {
    public static let shared = NativeFeedModelCache()
    public static let prewarmCount = 5

    private struct Entry {
        let model: ChatFeedModel
        let seedKey: String
        var lastUsed = Date()
        var lastCatchUp = Date.distantPast
    }

    private var entries: [String: Entry] = [:] // "instanceID|threadID"
    private let maxEntries = 8

    // Where the reader left each thread's feed — the scroll position's half of
    // "parking". The model survives a thread switch but the VIEW (and its
    // scroll offset) is rebuilt per thread, so without this every switch-back
    // landed at the bottom regardless of where the reader was. An absent entry
    // means "was at the bottom": the next open pins to newest, exactly the
    // pre-anchor behaviour. Same lifetime as the parked model on purpose —
    // an evicted or rebuilt model drops its anchor too, so a cold reload
    // never chases a row it may no longer hold.
    public struct FeedScrollAnchor: Equatable {
        public let rowID: Int64      // the message row to put back on screen
        public let fraction: CGFloat // its top's 0…1 travel within the viewport
        public init(rowID: Int64, fraction: CGFloat) {
            self.rowID = rowID
            self.fraction = fraction
        }
    }

    private var anchors: [String: FeedScrollAnchor] = [:]

    public func scrollAnchor(instance instanceID: String, thread threadID: String) -> FeedScrollAnchor? {
        anchors[instanceID + "|" + threadID]
    }

    public func setScrollAnchor(_ anchor: FeedScrollAnchor?, instance instanceID: String, thread threadID: String) {
        anchors[instanceID + "|" + threadID] = anchor
    }

    // One tamper-evidence monitor per instance (docs/tamper-evidence.md, #573),
    // shared by every thread's model so gossip from any chat feeds one chain
    // view. The app polls it (pollIntegrity) on connect/foreground and mounts
    // the failure banner on it.
    private var monitors: [String: IntegrityMonitor] = [:]

    /// The instance's integrity monitor, lazily created (per-instance
    /// UserDefaults storage). Observe its `unresolved` for the failure banner;
    /// read `reportLines()` for /integrity.
    public func integrityMonitor(for instance: SavedInstance) -> IntegrityMonitor {
        if let m = monitors[instance.id] { return m }
        let m = IntegrityMonitor(store: UserDefaultsIntegrityStore(host: instance.id))
        monitors[instance.id] = m
        return m
    }

    /// Verify the instance's checkpoint chain now — the app calls this on
    /// connect + foreground (the native twin of the web's poll on ws.onopen +
    /// slow interval). Silent on a network error; alerts surface via the
    /// monitor's `unresolved` (the banner) and /integrity. Returns whether the
    /// checkpoint fetches all reached the server — the throttle below only
    /// counts a poll that actually checked something.
    ///
    /// One poll per instance at a time: a caller arriving while one is in
    /// flight JOINS it and gets its answer. Two overlapping polls each read
    /// the chain from the head the other is advancing, and a page answered
    /// against the older head reads as a rollback — a false tamper alert. (Two
    /// windows on one space both fire on activation; activation lands on a
    /// mount poll.) The poll runs unstructured, so a caller's cancellation
    /// (a view task torn down by a chat switch) never cuts it short.
    @discardableResult
    public func pollIntegrity(for instance: SavedInstance) async -> Bool {
        if let running = pollsInFlight[instance.id] { return await running.task.value }
        pollSerial &+= 1
        let serial = pollSerial
        let task = Task { await self.pollIntegrityOnce(for: instance) }
        pollsInFlight[instance.id] = (serial, task)
        let reached = await task.value
        if pollsInFlight[instance.id]?.serial == serial { pollsInFlight[instance.id] = nil }
        return reached
    }

    private var pollsInFlight: [String: (serial: UInt64, task: Task<Bool, Never>)] = [:]
    private var pollSerial: UInt64 = 0

    private func pollIntegrityOnce(for instance: SavedInstance) async -> Bool {
        guard let base = instance.baseURL else { return false }
        let api = LChatAPI(baseURL: base, token: instance.deviceToken)
        let monitor = integrityMonitor(for: instance)
        var reached = true
        await monitor.poll { after in
            let page = await api.checkpoints(after: after)
            if page == nil { reached = false }
            return page
        }
        await sampleInclusion(instance: instance, api: api, monitor: monitor)
        return reached
    }

    // The feed-mount poll's throttle. The Mac feed polls from `.task` on
    // mount, and a chat switch REBUILDS the feed — so every switch ran the
    // whole poll (checkpoints, a threads() list, the latest page of two
    // threads, their proofs) on the network while the new chat was trying to
    // settle. Once a minute per instance keeps the monitor exactly as honest
    // at a reading pace; explicit connect/foreground polls stay unthrottled.
    private var mountPollThrottle = PollThrottle(interval: 60)

    /// `pollIntegrity`, at most once per `PollThrottle.interval` per instance —
    /// for triggers that fire on every view mount rather than on a real
    /// connect or foreground.
    public func pollIntegrityIfDue(for instance: SavedInstance) async {
        guard let slot = mountPollThrottle.shouldRun(instance.id, now: Date()) else { return }
        await runThrottledPoll(instance, slot: slot)
    }

    /// `pollIntegrity` now, whatever the throttle says — for the real
    /// "things may have changed" moments (the app becoming active). Joins a
    /// poll already in flight rather than overlapping it. A successful run
    /// still resets the window, so the next mount skips.
    public func pollIntegrityNow(for instance: SavedInstance) async {
        let slot = mountPollThrottle.markRun(instance.id, now: Date())
        await runThrottledPoll(instance, slot: slot)
    }

    private func runThrottledPoll(_ instance: SavedInstance, slot: PollThrottle.Slot) async {
        let reached = await pollIntegrity(for: instance)
        // A poll that never reached the server checked nothing: give the slot
        // back so the next mount tries again instead of waiting out a minute
        // of unverified chain — but only OUR slot. A newer run that took it
        // since keeps its window, whatever became of this one.
        if !reached { mountPollThrottle.release(instance.id, slot: slot) }
    }

    /// Prove a few messages this device can see are committed to the verified
    /// chain (docs/tamper-evidence.md client sampling). Native doesn't cache raw
    /// ciphertext, so we re-fetch a couple of recent rows (ServerMessage.blob),
    /// hash them the way the server did, and verify the inclusion proofs against
    /// roots the monitor trusts. Best-effort; a forged proof raises a bad-proof
    /// alert, a no-proof is never alarmed (could be too recent).
    private func sampleInclusion(instance: SavedInstance, api: LChatAPI, monitor: IntegrityMonitor) async {
        // A couple of threads, a few messages each — across many members over
        // time this covers the DB probabilistically at trivial per-poll cost.
        let threads = await api.threads().shuffled().prefix(2)
        var samples: [(msgID: Int64, blobHash: String)] = []
        for t in threads {
            let msgs = await api.messages(thread: t.id, after: 0).suffix(20).shuffled().prefix(3)
            for m in msgs where !m.blob.isEmpty {
                samples.append((msgID: m.id, blobHash: Checkpoint.blobHashHex(m.blob)))
            }
        }
        guard !samples.isEmpty else { return }
        await monitor.sampleAndVerify(samples) { msgID in await api.checkpointProof(msgID: msgID) }
    }

    // The latest decrypted roster names per instance (uid → name) — seeded
    // into every model this cache hands out and pushed into parked ones on
    // each ThreadStore fold, so bubble headers resolve against the current
    // roster without a model rebuild.
    private var senderNames: [String: [String: String]] = [:]

    /// The latest resolved names for an instance (uid → the name this member
    /// shows, per-viewer names included) — the webview embed seed reads this,
    /// so the page can display my names without ever holding a key.
    public func names(instance instanceID: String) -> [String: String] {
        senderNames[instanceID] ?? [:]
    }

    /// Fired on every fresh fold's names, after the models update — the app
    /// layer pushes the map into its cached webviews (FeedWebCache), whose
    /// baked boot seeds otherwise go stale when someone renames.
    public var onNamesUpdate: ((String, [String: String]) -> Void)?

    /// A fresh roster fold's names: remember them for models created later,
    /// and update the live/parked ones now.
    public func updateSenderNames(instance instanceID: String, labels: [String: String]) {
        senderNames[instanceID] = labels
        for (key, entry) in entries where key.hasPrefix(instanceID + "|") {
            if entry.model.senderNames != labels { entry.model.senderNames = labels }
        }
        onNamesUpdate?(instanceID, labels)
    }

    // The @mention index per instance — the senderNames treatment: seeded
    // into models handed out later, pushed into live/parked ones now, so a
    // rename (or a late label decrypt) restyles chips in every open feed.
    private var mentionIndexes: [String: MentionIndex] = [:]

    /// A fresh roster fold's mention index — from ThreadStore, beside its
    /// updateSenderNames call.
    public func updateMentionIndex(instance instanceID: String, index: MentionIndex) {
        mentionIndexes[instanceID] = index
        for (key, entry) in entries where key.hasPrefix(instanceID + "|") {
            if entry.model.mentionIndex != index { entry.model.mentionIndex = index }
        }
    }

    // The muted-people set per instance (#578) — the senderNames treatment:
    // seeded into models handed out later, pushed into live/parked ones now,
    // so a mute folds the person's bubbles in every open feed at once.
    private var mutedPeople: [String: Set<String>] = [:]

    /// A fresh prefs load's (or local toggle's) muted set — from ThreadStore.
    public func updateMutedPeople(instance instanceID: String, muted: Set<String>) {
        mutedPeople[instanceID] = muted
        for (key, entry) in entries where key.hasPrefix(instanceID + "|") {
            if entry.model.mutedPeople != muted { entry.model.mutedPeople = muted }
        }
    }

    /// The live model for a thread — reused (and re-marked recent) when parked,
    /// created and started when not.
    public func model(for instance: SavedInstance, thread: ChatThread, myUserId: String) -> ChatFeedModel {
        let key = instance.id + "|" + thread.id
        if var entry = entries[key], entry.seedKey == thread.threadKeyB64 {
            entry.lastUsed = Date()
            // A parked model missed whatever the NSE / background refresh
            // filed while the app was suspended — merge it from disk now, so
            // a notification tap lands on an already-caught-up chat. Throttled
            // (#465): the open chat screen re-inits (and lands back here) on
            // EVERY ThreadStore publish, and each catch-up is a full store
            // page read; while the app is live the model's own socket keeps
            // it current anyway (the NSE only files while we're suspended,
            // and foregrounding runs its own catchUpFromStore).
            let model = entry.model
            model.integrity = integrityMonitor(for: instance)
            if Date().timeIntervalSince(entry.lastCatchUp) > 2 {
                entry.lastCatchUp = Date()
                Task { await model.catchUpFromStore() }
            }
            entries[key] = entry
            // Same staleness for an ended DM (#578): the row the caller holds
            // is fresher than a park that slept through the dm_closed frame.
            model.noteDMClosed(thread.dmClosed)
            return entry.model
        }
        entries.removeValue(forKey: key)?.model.stop()
        anchors.removeValue(forKey: key) // a rebuilt model starts at the bottom, like new
        let model = ChatFeedModel(instance: instance, thread: thread, myUserId: myUserId)
        model.senderNames = senderNames[instance.id] ?? [:]
        model.mutedPeople = mutedPeople[instance.id] ?? []
        model.mentionIndex = mentionIndexes[instance.id]
        model.integrity = integrityMonitor(for: instance) // tamper-evidence gossip
        model.start()
        entries[key] = Entry(model: model, seedKey: thread.threadKeyB64)
        evictIfNeeded()
        return model
    }

    /// The thread's parked model if it already has messages to show — read
    /// WITHOUT creating one (nil otherwise). The Mac switcher's question: a
    /// warm chat settles in a beat, so holding the outgoing chat over it until
    /// it does is a clean cut; a cold one shows a spinner that must not be
    /// covered.
    public func warmModel(instance instanceID: String, thread: ChatThread) -> ChatFeedModel? {
        guard let entry = entries[instanceID + "|" + thread.id],
              entry.seedKey == thread.threadKeyB64,
              entry.model.ready, !entry.model.messages.isEmpty else { return nil }
        return entry.model
    }

    /// Flip a parked model's ended-DM flag (#578): ThreadStore's own
    /// close/reopen reaches an open pane immediately, without waiting for the
    /// server's echo frame. A thread with no parked model is a no-op — the
    /// next model is seeded from its (already updated) row.
    public func noteDMClosed(instance instanceID: String, thread threadID: String, closed: Bool) {
        entries[instanceID + "|" + threadID]?.model.noteDMClosed(closed)
    }

    /// Warm the top of the sidebar so first taps land on already-folded feeds.
    public func warm(instance: SavedInstance, threads: [ChatThread], myUserId: String) {
        for thread in threads.prefix(Self.prewarmCount) where !thread.threadKeyB64.isEmpty {
            _ = model(for: instance, thread: thread, myUserId: myUserId)
        }
    }

    public func remove(instance instanceID: String, thread threadID: String) {
        let key = instanceID + "|" + threadID
        entries.removeValue(forKey: key)?.model.stop()
        anchors.removeValue(forKey: key)
    }

    private func evictIfNeeded() {
        while entries.count > maxEntries,
              let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.model.stop()
            anchors.removeValue(forKey: oldest.key)
        }
    }
}

// A per-key "at most once per interval" gate. The slot is taken when a run
// STARTS, so a run still in flight also holds off the next caller — two quick
// mounts never overlap their network work.
struct PollThrottle {
    // Who took a slot: release only frees the slot its own run took.
    typealias Slot = UInt64

    let interval: TimeInterval
    private var lastRun: [String: (at: Date, slot: Slot)] = [:]
    private var nextSlot: Slot = 0

    init(interval: TimeInterval) { self.interval = interval }

    // The slot to run under, or nil while the last run's window is open.
    mutating func shouldRun(_ key: String, now: Date) -> Slot? {
        if let last = lastRun[key], now.timeIntervalSince(last.at) < interval { return nil }
        return markRun(key, now: now)
    }

    // Take the slot unconditionally (a forced run).
    @discardableResult
    mutating func markRun(_ key: String, now: Date) -> Slot {
        nextSlot &+= 1
        lastRun[key] = (now, nextSlot)
        return nextSlot
    }

    // Hand the slot back — the run it covered failed, so the next caller
    // runs. A no-op once a newer run owns the slot.
    mutating func release(_ key: String, slot: Slot) {
        if lastRun[key]?.slot == slot { lastRun[key] = nil }
    }
}
