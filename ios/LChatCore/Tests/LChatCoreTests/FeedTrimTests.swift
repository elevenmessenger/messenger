import XCTest
@testable import LChatCore

// 🤖 The history trim (FeedTrim + ChatFeedModel.trimHistoryIfIdle): a reader
// back at the bottom sheds the history they scrolled back through, so a long
// chat doesn't stay slow for the app's lifetime. Pinned here: when a trim is
// due, that it never drops an unsent message, that every in-flight inserter
// blocks it, that reply tallies on kept roots don't move, and that scrolling
// back up after a trim re-reads the dropped range from the store without
// re-growing it through catch-up.
final class FeedTrimTests: XCTestCase {
    typealias Message = ChatFeedModel.Message

    private func msg(_ id: Int64, reply: ReplyRef? = nil, pending: Bool = false) -> Message {
        var p = MessagePayload()
        p.name = "Ada"
        p.text = "m\(id)"
        p.replyTo = reply
        var m = Message(id: id, name: "Ada", text: "m\(id)", mine: false, at: id,
                        edited: false, reply: reply, raw: p)
        m.pending = pending
        return m
    }

    private func run(_ ids: ClosedRange<Int64>) -> [Message] { ids.map { msg($0) } }

    // ---- when a trim is due -------------------------------------------------

    func testNoTrimWithinKeepPlusSlack() {
        let atLimit = run(1...Int64(FeedTrim.keep + FeedTrim.slack))
        XCTAssertNil(FeedTrim.trimmed(atLimit),
                     "one scroll-back page past the window must not churn a trim")
        XCTAssertNil(FeedTrim.trimmed(run(1...Int64(FeedTrim.keep))), "a fresh open is never trimmed")
    }

    func testTrimKeepsTheNewestWindow() {
        let list = run(1...Int64(FeedTrim.keep + FeedTrim.slack + 1))
        let kept = FeedTrim.trimmed(list)
        XCTAssertEqual(kept?.count, FeedTrim.keep)
        XCTAssertEqual(kept?.first?.id, Int64(FeedTrim.slack + 2))
        XCTAssertEqual(kept?.last?.id, list.last?.id, "the newest message always stays")
    }

    func testPendingCopiesAreNeverTrimmed() {
        let base: Int64 = 1 << 62
        var list = run(1...500)
        list.append(msg(base, pending: true))
        list.append(msg(base + 1, pending: true))
        let kept = FeedTrim.trimmed(list)
        XCTAssertEqual(kept?.filter(\.pending).map(\.id), [base, base + 1])
        XCTAssertEqual(kept?.filter { !$0.pending }.count, FeedTrim.keep,
                       "pending copies don't count against the window")
        // Defensive: a pending copy out of order (in the dropped prefix) still survives.
        var odd = run(1...500)
        odd.insert(msg(base + 7, pending: true), at: 3)
        XCTAssertTrue(FeedTrim.trimmed(odd)?.contains { $0.id == base + 7 } == true)
        // Pending rows alone never make a trim due.
        let mostlyPending = run(1...Int64(FeedTrim.keep + FeedTrim.slack))
            + (0..<Int64(200)).map { msg(base + $0, pending: true) }
        XCTAssertNil(FeedTrim.trimmed(mostlyPending))
    }

    // ---- what blocks it -----------------------------------------------------

    func testEveryInFlightInserterBlocksTheTrim() {
        let idle = FeedTrim.Gate(ready: true, loadingOlder: false, loadingHistory: false,
                                 pagingBack: false, projecting: false, holds: 0)
        XCTAssertTrue(idle.isIdle)
        var g = idle; g.ready = false
        XCTAssertFalse(g.isIdle, "nothing to trim before the first page")
        g = idle; g.loadingOlder = true
        XCTAssertFalse(g.isIdle, "a scroll-back page was cut against the pre-trim oldest")
        g = idle; g.loadingHistory = true
        XCTAssertFalse(g.isIdle, "the open/reconnect re-pull is still folding")
        g = idle; g.pagingBack = true
        XCTAssertFalse(g.isIdle, "a search/quote jump is walking back to its target")
        g = idle; g.projecting = true
        XCTAssertFalse(g.isIdle, "an app projection lands under its original id")
        g = idle; g.holds = 1
        XCTAssertFalse(g.isIdle, "a mounted feed, saved anchor or open reply thread")
    }

    // ---- reply tallies ------------------------------------------------------

    func testTalliesOnKeptRootsSurviveATrim() {
        // Root 350 sits inside the kept window (ids 301…500) with two thread
        // replies; root 50 falls outside it, but its thread replies (400, 410)
        // are new enough to stay.
        var list: [Message] = (1...500).map { id -> Message in
            switch id {
            case 360, 370: return msg(Int64(id), reply: ReplyRef(id: 350, thread: true))
            case 400, 410: return msg(Int64(id), reply: ReplyRef(id: 50, thread: true))
            default: return msg(Int64(id))
            }
        }
        ChatFeedModel.refreshReplyCounts(&list)
        XCTAssertEqual(list.first { $0.id == 350 }?.replyCount, 2)
        XCTAssertFalse(ChatFeedModel.mainFeedItems(list).contains { $0.id == 400 },
                       "before the trim, root 50 is loaded and carries its replies")

        guard var kept = FeedTrim.trimmed(list) else { return XCTFail("trim due") }
        ChatFeedModel.refreshReplyCounts(&kept)
        XCTAssertEqual(kept.first?.id, 301)
        XCTAssertEqual(kept.first { $0.id == 350 }?.replyCount, 2,
                       "a suffix cut keeps every reply of a kept root (replies outrank roots)")
        XCTAssertEqual(kept.first { $0.id == 400 }?.threadReplyCount, 2)
        let feed = ChatFeedModel.mainFeedItems(kept).map(\.id)
        XCTAssertTrue(feed.contains(400) && feed.contains(410),
                      "a reply whose root was trimmed degrades inline, never vanishes")
        XCTAssertFalse(feed.contains(360), "replies of a kept root stay in its thread")
    }

    // ---- store-backed scroll-back + catch-up --------------------------------

    func testStoreRangeAndCatchUpFilters() {
        let rows = [5, 9, 10, 11].map {
            MessageStore.StoredMessage(id: Int64($0), at: 0, edited: false,
                                       reactions: [], payload: MessagePayload())
        }
        XCTAssertEqual(FeedTrim.withinTrimmedRange(rows, floor: 10).map(\.id), [10, 11],
                       "below the floor the store's coverage is unknown — the network answers")
        XCTAssertTrue(FeedTrim.catchUpAdmits(3, oldestLoaded: nil), "untrimmed: unchanged")
        XCTAssertTrue(FeedTrim.catchUpAdmits(401, oldestLoaded: 301))
        XCTAssertFalse(FeedTrim.catchUpAdmits(250, oldestLoaded: 301),
                       "trimmed history is scroll-back's to re-read, not a missed arrival")
    }

    #if DEBUG
    @MainActor
    private func makeModel(origin: String) -> ChatFeedModel {
        let inst = SavedInstance(origin: origin, deviceToken: "tok",
                                 screenName: "Ada", userPub: "", userPriv: "")
        let thread = ChatThread(id: "t1", kind: "dm", title: "Trim", preview: "",
                                lastAt: 0, unread: false, pinned: false, hidden: false,
                                members: [], threadKeyB64: "")
        return ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
    }

    @MainActor
    func testModelTrimRespectsHoldsAndRearmsScrollBack() {
        let model = makeModel(origin: "https://trim-\(UUID().uuidString).invalid")
        model._testInject(messages: run(1...500))
        model.setTrimHold("replythread|x", true)
        XCTAssertFalse(model.trimHistoryIfIdle(), "an open reply thread holds the history")
        XCTAssertEqual(model.messages.count, 500)
        model.setTrimHold("replythread|x", false)
        XCTAssertTrue(model.trimHistoryIfIdle())
        XCTAssertEqual(model.messages.map(\.id), Array(301...500))
        XCTAssertEqual(model.feedMessages.count, FeedTrim.keep, "the feed list follows the fold")
        XCTAssertFalse(model.exhausted, "there is history above the boundary again")
        XCTAssertFalse(model.trimHistoryIfIdle(), "already inside the window")
    }

    @MainActor
    func testScrollBackAfterTrimReadsTheStoreAndCatchUpDoesNotRegrow() async {
        let origin = "https://trim-\(UUID().uuidString).invalid"
        let store = MessageStore.shared
        // The store mirrors what the model folded — here lagging the newest
        // rows (their detached upserts not landed yet), so its newest-200
        // page reaches below the trim boundary: exactly the case catch-up's
        // floor exists for.
        let stored = (1...350).map { id -> MessageStore.StoredMessage in
            var p = MessagePayload()
            p.name = "Ada"
            p.text = "m\(id)"
            return .init(id: Int64(id), at: Int64(id), edited: false, reactions: [], payload: p)
        }
        await store.upsert(instance: origin, thread: "t1", stored)
        let model = makeModel(origin: origin)
        model._testInject(messages: run(1...500))
        XCTAssertTrue(model.trimHistoryIfIdle())
        XCTAssertEqual(model.messages.first?.id, 301)

        // A catch-up right after the trim (the cache re-handing the parked
        // model) must not pull the trimmed rows back in.
        await model.catchUpFromStore()
        XCTAssertEqual(model.messages.first?.id, 301, "catch-up must not re-grow the trimmed range")
        XCTAssertEqual(model.messages.count, FeedTrim.keep)

        // Scrolling back up re-reads the dropped range from disk, a page at a
        // time — no network involved (the origin doesn't resolve).
        await model.loadOlder()
        XCTAssertEqual(model.messages.first?.id, 201)
        XCTAssertEqual(model.messages.count, 300)
        XCTAssertFalse(model.exhausted)
        await store.clear(instance: origin)
    }
    #endif
}
