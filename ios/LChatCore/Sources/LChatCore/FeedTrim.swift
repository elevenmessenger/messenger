import Foundation

// 🤖 The scroll-back trim policy for a ChatFeedModel's in-memory history.
//
// WHY: `messages` only ever grew. The store page, the network page, every
// scroll-back page and every live frame stayed folded for the model's whole
// life, and NativeFeedModelCache keeps up to eight models parked. The feed
// containers do O(n) work over that list on every publish, so a chat you once
// scrolled a long way back in stayed slow until the app quit. A reader back at
// the bottom no longer needs those rows: drop them, keep a window the size of
// a fresh open, and let scrolling up page them back in (from the local store
// first — they were mirrored there as they folded — see ChatFeedModel's
// loadOlder).
//
// Pure on purpose: the decisions here (when a trim is due, what it may drop,
// what blocks it) are the parts that can lose a reader's place or their
// unsent message, so each one is a unit test (FeedTrimTests) rather than a
// property of view timing.
public enum FeedTrim {
    /// How many settled (server-confirmed) messages a trim keeps — the size
    /// of a fresh open (the local store's page, MessageStore.page's 200). The
    /// Mac feed lays out EVERY loaded row (a plain VStack, not lazy), so this
    /// number directly bounds its layout cost: kept tight on purpose.
    /// catchUpFromStore's newest-page read can reach below a window this
    /// size, which is what its trimmed-model floor (catchUpAdmits) is for.
    public static let keep = 200

    /// How far past `keep` the list must grow before a trim is due — one
    /// server page (100 rows). Without it, every scroll-back page past the
    /// window would be trimmed straight off again on the next return to the
    /// bottom, churning a full feed re-layout for a handful of rows.
    public static let slack = 100

    /// Everything that must be quiet before a trim may run. Each flag names a
    /// path that is about to insert rows relative to the CURRENT oldest row;
    /// trimming underneath it would let those rows land below the new
    /// boundary, move the scroll-back cursor past the gap, and lose the
    /// messages between for good.
    public struct Gate: Equatable, Sendable {
        /// The first history page is in (before that there is nothing to trim
        /// and the open's own store/network merge is still running).
        public var ready: Bool
        /// A scroll-back page is in flight — its request was cut against the
        /// pre-trim oldest id.
        public var loadingOlder: Bool
        /// The open / reconnect re-pull is in flight.
        public var loadingHistory: Bool
        /// A jump (search hit, quote tap, notification) is walking history
        /// back to its target — trimming mid-walk would undo its progress.
        public var pagingBack: Bool
        /// An app-host projection is awaiting its answer; it folds under its
        /// original (possibly old) id when it lands.
        public var projecting: Bool
        /// Live holds: a mounted Mac feed, a Mac reader parked scrolled away
        /// (their saved anchor row must survive), an open reply-thread view.
        public var holds: Int

        public init(ready: Bool, loadingOlder: Bool, loadingHistory: Bool,
                    pagingBack: Bool, projecting: Bool, holds: Int) {
            self.ready = ready
            self.loadingOlder = loadingOlder
            self.loadingHistory = loadingHistory
            self.pagingBack = pagingBack
            self.projecting = projecting
            self.holds = holds
        }

        public var isIdle: Bool {
            ready && !loadingOlder && !loadingHistory && !pagingBack && !projecting && holds == 0
        }
    }

    /// The trimmed list, or nil when no trim is due. Keeps the newest `keep`
    /// settled messages and EVERY pending optimistic copy (wherever it sits —
    /// they normally trail the list, ids ≥ 1<<62, but an unsent message must
    /// never vanish whatever the order). The cut is a suffix by server id, so
    /// a kept thread root keeps every reply (a reply's id is always above its
    /// root's) and its tally is unchanged; a reply whose root falls outside
    /// the window degrades to an inline bubble, the existing paged-out rule
    /// (mainFeedItems).
    public static func trimmed(_ list: [ChatFeedModel.Message],
                               keep: Int = keep,
                               slack: Int = slack) -> [ChatFeedModel.Message]? {
        let settled = list.reduce(0) { $0 + ($1.pending ? 0 : 1) }
        guard keep > 0, settled > keep + slack else { return nil }
        // Walk back from the newest until `keep` settled rows are counted:
        // that index is the first row kept.
        var seen = 0
        var cut = list.endIndex
        while cut > list.startIndex, seen < keep {
            cut -= 1
            if !list[cut].pending { seen += 1 }
        }
        return list[..<cut].filter(\.pending) + list[cut...]
    }

    /// The rows of a store page that fall inside the range a trim dropped —
    /// [floor, …). Below the floor the store's coverage is unknown (it may
    /// have gaps the network never filled), so those rows are left to the
    /// network path rather than risk folding across a hole.
    public static func withinTrimmedRange(_ stored: [MessageStore.StoredMessage],
                                          floor: Int64) -> [MessageStore.StoredMessage] {
        stored.filter { $0.id >= floor }
    }

    /// Whether catchUpFromStore may merge a stored row this model doesn't
    /// hold. Catch-up exists for rows filed while the app was suspended — new
    /// rows. On a trimmed model, a stored row below the oldest loaded one is
    /// the trimmed history itself; merging it would re-grow the range and,
    /// worse, put a lone old row under the cursor with a gap above it.
    /// `oldestLoaded` is nil on an untrimmed model, which admits everything
    /// (today's behaviour, unchanged).
    public static func catchUpAdmits(_ id: Int64, oldestLoaded: Int64?) -> Bool {
        guard let oldestLoaded else { return true }
        return id > oldestLoaded
    }
}
