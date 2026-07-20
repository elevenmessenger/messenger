import Foundation

// 🤖 Serialize fire-and-forget async work with trailing-edge coalescing:
// while one pass runs, any number of further run() calls collapse into ONE
// rerun after it finishes (using the running call's closure — callers all
// request the same work). Built for ThreadStore.refresh, which refires on
// every socket frame and from several UI paths while a full pass takes a
// second-plus on a big space: uncoalesced, overlapping passes raced
// duplicate /api/threads fetches and stacked their folds' publishes into
// the 120–270ms frame hitches the 2026-07-20 device trace pinned on
// NativeChatScreen's re-render. Callers that arrive mid-pass return
// immediately — the trailing rerun guarantees eventual freshness, which is
// exactly the repaint semantic every caller wants.
@MainActor
public final class CoalescedRunner {
    private var running = false
    private var queued = false

    public init() {}

    public func run(_ pass: @MainActor () async -> Void) async {
        if running {
            queued = true
            return
        }
        running = true
        defer { running = false }
        repeat {
            queued = false
            await pass()
        } while queued
    }
}
