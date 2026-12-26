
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
    /// monitor's `unresolved` (the banner) and /integrity.
    public func pollIntegrity(for instance: SavedInstance) async {
        guard let base = instance.baseURL else { return }
        let api = LChatAPI(baseURL: base, token: instance.deviceToken)
        let monitor = integrityMonitor(for: instance)
        await monitor.poll { after in await api.checkpoints(after: after) }
        await sampleInclusion(instance: instance, api: api, monitor: monitor)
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

    // 🤖 The thread whose model was handed out last. Asking again for that
    // same model is the open chat's own screen re-running on a sidebar /
    // presence publish, not an arrival back from somewhere else — so it skips
    // the reuse catch-up below (a store page read plus a main-thread pass
    // over every loaded message, re-run at most every 2s for as long as the
    // space is busy). The model's own socket is what keeps an open chat
    // current. Catch-up still runs when a DIFFERENT model was handed out in
    // between, and (iOS) for the first hand-out after a suspension — see init.
    private var lastServedKey: String?

    private init() {
        // 🤖 iOS: forget the open chat on the way into the background. While
        // suspended the NSE files pushed messages to disk that no socket saw,
        // and the scene-phase catch-up covers only the chat ON SCREEN — so
        // "open A, back to the list, suspend, tap A's notification" must not
        // read as the same screen re-running. The Mac has no NSE. The raw
        // name keeps LChatCore free of app-only UIKit API (as BlobImageLoader).
        #if !canImport(AppKit) || targetEnvironment(macCatalyst)
        NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationDidEnterBackgroundNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.lastServedKey = nil }
        }
        #endif
    }

    /// The live model for a thread — reused (and re-marked recent) when parked,
    /// created and started when not.
    public func model(for instance: SavedInstance, thread: ChatThread, myUserId: String) -> ChatFeedModel {
        let key = instance.id + "|" + thread.id
        let model = resolve(key, instance: instance, thread: thread, myUserId: myUserId,
                            catchUp: key != lastServedKey)
        lastServedKey = key
        return model
    }

    private func resolve(_ key: String, instance: SavedInstance, thread: ChatThread,
                         myUserId: String, catchUp: Bool) -> ChatFeedModel {
        if var entry = entries[key], entry.seedKey == instance.seed(for: thread) {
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
            if catchUp, Date().timeIntervalSince(entry.lastCatchUp) > 2 {
                entry.lastCatchUp = Date()
                #if DEBUG
                _testCatchUps += 1
                #endif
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
        entries[key] = Entry(model: model, seedKey: instance.seed(for: thread))
        evictIfNeeded()
        return model
    }

    /// 🤖 Re-mark a thread's model recent without the reuse path's catch-up.
    /// The iOS chat screen used to stay at the LRU's front by re-initing on
    /// every ThreadStore publish (each init landing in model(for:)); now that
    /// the re-inits are skipped, its gate calls this instead, so a long-open
    /// chat — or one under a pushed chat — is never the model evicted (and
    /// stopped) while still on screen.
    public func touch(instance instanceID: String, thread threadID: String) {
        entries[instanceID + "|" + threadID]?.lastUsed = Date()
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
            let key = instance.id + "|" + thread.id
            // 🤖 Already parked: leave it be. Re-marking it recent here made
            // every space open bump its top five to the LRU's front, evicting
            // other spaces' models (and their saved scroll anchors) after a
            // few space switches; nothing was opened, so nothing is "used".
            if let entry = entries[key], entry.seedKey == instance.seed(for: thread) { continue }
            // Warming only fills free slots, and a warmed model sorts as least
            // recent: a guess about the next tap must never evict a model the
            // reader actually used. Opening it re-marks it recent.
            guard entries.count < maxEntries else { return }
            // Not a hand-out: lastServedKey stays the chat actually on screen.
            _ = resolve(key, instance: instance, thread: thread, myUserId: myUserId,
                        catchUp: false)
            entries[key]?.lastUsed = .distantPast
        }
    }

    public func remove(instance instanceID: String, thread threadID: String) {
        let key = instanceID + "|" + threadID
        entries.removeValue(forKey: key)?.model.stop()
        anchors.removeValue(forKey: key)
    }

    #if DEBUG
    // 🤖 Seams for NativeFeedModelCacheGateTests. The cache is a process-wide
    // singleton, so tests reset it around themselves; catch-ups are counted
    // where they're scheduled because one on an unready model is a no-op
    // nothing else can observe; and recency is set explicitly, both to beat
    // the 2s catch-up throttle (which would otherwise hide a second catch-up)
    // and so eviction order never rests on two Date() calls differing.
    public private(set) var _testCatchUps = 0

    public func _testReset() {
        for entry in entries.values { entry.model.stop() }
        entries.removeAll()
        anchors.removeAll()
        lastServedKey = nil
        _testCatchUps = 0
    }

    public func _testIsParked(instance instanceID: String, thread threadID: String) -> Bool {
        entries[instanceID + "|" + threadID] != nil
    }

    public func _testLastUsed(instance instanceID: String, thread threadID: String) -> Date? {
        entries[instanceID + "|" + threadID]?.lastUsed
    }

    /// Backdate a parked entry: its recency, and its last catch-up past the throttle.
    public func _testAge(instance instanceID: String, thread threadID: String, lastUsed: Date) {
        let key = instanceID + "|" + threadID
        entries[key]?.lastUsed = lastUsed
        entries[key]?.lastCatchUp = .distantPast
    }
    #endif

    private func evictIfNeeded() {
        while entries.count > maxEntries,
              let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.model.stop()
            anchors.removeValue(forKey: oldest.key)
        }
    }
}
