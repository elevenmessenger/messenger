import Foundation

// 🤖 Resolves a tapped notification's thread id to the space that owns it.
// The tap route used to hang everything on one source — the SharedThreadKeys
// entry the ThreadStore folds park — and bailed SILENTLY when it was missing
// or its origin no longer matched a saved instance (stale park, re-added
// space, wiped keychain): the app cold-launched to the chat list and the tap
// just… did nothing (the 2026-07-28 report). Resolution now falls back down
// the same ladder the data actually lives in, and the caller can always tell
// why a tap still couldn't route.
public enum NotificationRoute {
    /// Where a resolution came from — the caller logs it so a stranded tap in
    /// the field names its failing rung instead of vanishing.
    public enum Resolution {
        case parkedKey(SavedInstance)   // SharedThreadKeys entry matched
        case snapshot(SavedInstance)    // found in a space's thread snapshot
        case onlySpace(SavedInstance)   // one signed-in space — must be it
        case unresolved
    }

    /// The production ladder. `entryOrigin` and `snapshotHasThread` are seams
    /// so the ladder's order and edge cases stay unit-testable without a
    /// keychain (ThreadStoreTests pattern).
    public static func resolve(threadID: String,
                               instances: [SavedInstance],
                               entryOrigin: (String) -> String? = {
                                   SharedThreadKeys.lookup(threadID: $0)?.origin
                               },
                               snapshotHasThread: (String, String) -> Bool = { origin, thread in
                                   ThreadListSnapshot.load(origin: origin)?
                                       .rows.contains { $0.id == thread } ?? false
                               }) -> Resolution {
        if let origin = entryOrigin(threadID),
           let inst = instances.first(where: { $0.origin == origin }) {
            return .parkedKey(inst)
        }
        // Stale or missing park: each space's last folded thread list also
        // knows its thread ids (and survives the park being wiped).
        if let inst = instances.first(where: { snapshotHasThread($0.origin, threadID) }) {
            return .snapshot(inst)
        }
        // One signed-in space — the thread can only be there. A genuinely new
        // thread resolves inside the chat screen's own hydrate + refresh once
        // pushed; that beats dropping the tap on the floor.
        let active = instances.filter { !$0.isArchived }
        if active.count == 1 { return .onlySpace(active[0]) }
        if instances.count == 1 { return .onlySpace(instances[0]) }
        return .unresolved
    }
}
