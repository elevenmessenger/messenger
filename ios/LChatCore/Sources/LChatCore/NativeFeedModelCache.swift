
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

    // The last time the app came (back) to the foreground — the only moment a
    // parked model can actually be behind the on-disk store. The platform
    // shell stamps it (iOS: RootView on scenePhase → .active).
    private var lastWake = Date()
    public func noteWake() { lastWake = Date() }

    /// The live model for a thread — reused (and re-marked recent) when parked,
    /// created and started when not.
    public func model(for instance: SavedInstance, thread: ChatThread, myUserId: String) -> ChatFeedModel {
        let key = instance.id + "|" + thread.id
        if var entry = entries[key], entry.seedKey == thread.threadKeyB64 {
            entry.lastUsed = Date()
            // A parked model missed whatever the NSE / background refresh
            // filed while the app was SUSPENDED — merge it from disk once per
            // wake, so a notification tap lands on an already-caught-up chat.
            // Gated on noteWake() (not time-throttled): the open chat screen
            // re-inits (and lands back here) on every ThreadStore publish, and
            // the prewarm re-runs on every return to the list — the hitch log
            // showed those five-model catch-up bursts each dropping a frame.
            // While the app is live the models' own sockets keep them current;
            // the NSE only files while we're suspended.
            if entry.lastCatchUp < lastWake {
                entry.lastCatchUp = Date()
                let model = entry.model
                Task { await model.catchUpFromStore() }
            }
            entries[key] = entry
            return entry.model
        }
        entries.removeValue(forKey: key)?.model.stop()
        let model = ChatFeedModel(instance: instance, thread: thread, myUserId: myUserId)
        model.start()
        entries[key] = Entry(model: model, seedKey: thread.threadKeyB64)
        evictIfNeeded()
        return model
    }

    /// Warm the top of the sidebar so first taps land on already-folded feeds.
    public func warm(instance: SavedInstance, threads: [ChatThread], myUserId: String) {
        for thread in threads.prefix(Self.prewarmCount) where !thread.threadKeyB64.isEmpty {
            _ = model(for: instance, thread: thread, myUserId: myUserId)
        }
    }

    private func evictIfNeeded() {
        while entries.count > maxEntries,
              let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.model.stop()
        }
    }
}
