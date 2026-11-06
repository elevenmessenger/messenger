import Foundation

// 🤖 The feed change log (docs/feed-engine-spec.md § Migration, step 6).
//
// Every publish of `feedMessages` re-derives the whole list, and a container
// that only has the list must compare every row to find what one message
// did — the cost profiled on the Mac table (2026-11-05): an arrival in a
// 1,000-row chat spent most of its main-thread time rebuilding and comparing
// a key for every row. The fold paths already KNOW what they did, so they say
// so: the model records one `FeedChange` per publish, and a container asks
// for the changes since the revision it last applied. Anything a path can't
// vouch for is `.reset` — rebuild everything, exactly as before — so the log
// can only ever make a container skip work it has proven unnecessary.

public enum FeedChange: Equatable, Sendable {
    /// `count` rows joined the END of the feed; every other row is untouched.
    case appended(Int)
    /// These rows (Message.viewID) changed in place; no row moved, joined or left.
    case updated(Set<Int64>)
    /// Anything else. Rebuild from the list.
    case reset
}

extension ChatFeedModel {
    /// How many publishes the log remembers. A container further behind than
    /// this (a parked feed catching up) just rebuilds.
    static let feedChangeLogDepth = 64

    /// The changes since `revision`, oldest first — or nil when the log can't
    /// say (too far behind, or the container has never applied a revision).
    /// An empty array means nothing changed.
    public func feedChanges(since revision: Int) -> [FeedChange]? {
        guard revision <= feedRevision else { return nil }
        if revision == feedRevision { return [] }
        guard let first = feedChangeLog.first, first.revision <= revision + 1 else { return nil }
        return feedChangeLog.filter { $0.revision > revision }.map(\.change)
    }

    /// What one live fold did to the feed, as far as it can prove: a brand-new
    /// row at the very end whose rollup touched nothing else is an append;
    /// everything else (a late arrival mid-list, an echo re-keying its row, a
    /// reply that moved a tally) is a reset.
    nonisolated static func feedChange(for outcome: FoldOutcome, fullRollup: Bool,
                                       in list: [Message]) -> FeedChange {
        if case .inserted(let i) = outcome, !fullRollup, i == list.count - 1 { return .appended(1) }
        return .reset
    }

    /// Called from `messages.didSet` with the feed as it was. Takes the fold
    /// path's claim (`pendingFeedChange`), checks it against the lists in
    /// O(1) — a claim that doesn't fit becomes a reset, never a wrong skip —
    /// and appends it to the log.
    func recordFeedChange(from oldFeed: [Message]) {
        var change = pendingFeedChange ?? .reset
        pendingFeedChange = nil
        switch change {
        case .appended(let n):
            let fits = feedMessages.count == oldFeed.count + n
                && (oldFeed.isEmpty || feedMessages[oldFeed.count - 1].viewID == oldFeed[oldFeed.count - 1].viewID)
                && feedMessages.last?.viewID == messages.last?.viewID
            if !fits { change = .reset }
        case .updated:
            // A row edited in place: the feed has the same rows in the same order.
            if feedMessages.count != oldFeed.count
                || feedMessages.first?.viewID != oldFeed.first?.viewID
                || feedMessages.last?.viewID != oldFeed.last?.viewID { change = .reset }
        case .reset:
            break
        }
        feedRevision &+= 1
        feedChangeLog.append((feedRevision, change))
        if feedChangeLog.count > Self.feedChangeLogDepth {
            feedChangeLog.removeFirst(feedChangeLog.count - Self.feedChangeLogDepth)
        }
    }
}
