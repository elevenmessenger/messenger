import XCTest
@testable import LChatCore

// 🤖 Round-trips for the local message store: upsert → page, live-echo merge
// (bare echo must not clobber reactions), delete, and FTS search.
final class MessageStoreTests: XCTestCase {
    func testLeavingClearsOnlyTheSelectedGroupsHistoryAndSearch() async {
        let store = MessageStore.shared
        let instance = "test-\(UUID().uuidString)"
        var payload = MessagePayload()
        payload.text = "leaveregression"
        for thread in ["leaving", "staying"] {
            await store.upsert(instance: instance, thread: thread, [
                .init(id: 1, at: 100, edited: false, reactions: [], payload: payload)
            ])
            await store.setBackfillMark(instance: instance, thread: thread, oldest: 1, complete: true)
        }
        await store.clear(instance: instance, thread: "leaving")
        let left = await store.page(instance: instance, thread: "leaving")
        let staying = await store.page(instance: instance, thread: "staying")
        let hits = await store.search(instance: instance, query: "leaveregression")
        let mark = await store.backfillMark(instance: instance, thread: "leaving")
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(staying.count, 1)
        XCTAssertEqual(hits.map(\.thread), ["staying"])
        XCTAssertEqual(mark.oldest, 0)
        XCTAssertFalse(mark.complete)
        await store.clear(instance: instance)
    }

    func testRoundTripMergeAndSearch() async {
        let store = MessageStore.shared
        let instance = "test-\(UUID().uuidString)"
        var p = MessagePayload()
        p.text = "the quick encrypted fox"
        p.name = "Ada"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 1, at: 100, edited: false,
                  reactions: [Reaction(emoji: "👍", count: 2, mine: true)], payload: p)
        ])
        // A live echo (no reactions) must not clobber the stored tally.
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 1, at: 100, edited: false, reactions: [], payload: p)
        ])
        var page = await store.page(instance: instance, thread: "t1")
        XCTAssertEqual(page.count, 1)
        XCTAssertEqual(page[0].payload.text, "the quick encrypted fox")
        XCTAssertEqual(page[0].reactions.first?.count, 2)

        let hits = await store.search(instance: instance, query: "encrypted")
        XCTAssertEqual(hits.first?.message.id, 1)

        await store.delete(instance: instance, thread: "t1", id: 1)
        page = await store.page(instance: instance, thread: "t1")
        XCTAssertTrue(page.isEmpty)
        await store.clear(instance: instance)
    }

    // suspend() (the 0xdead10cc lock-hygiene close) gates the store until
    // resume(): a straggler write while suspended must no-op instead of
    // reopening the db (round two of the kill — a detached page-fold upsert
    // landing after the background close), and resume() restores everything
    // written before the gate went down.
    func testSuspendGatesUntilResume() async {
        let store = MessageStore.shared
        let instance = "test-\(UUID().uuidString)"
        var p = MessagePayload()
        p.text = "written before the suspend"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 1, at: 100, edited: false, reactions: [], payload: p)
        ])
        await store.suspend()
        // Reads and writes both no-op while the gate is down.
        var page = await store.page(instance: instance, thread: "t1")
        XCTAssertTrue(page.isEmpty)
        p.text = "straggler while suspended"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 2, at: 200, edited: false, reactions: [], payload: p)
        ])
        await store.resume()
        page = await store.page(instance: instance, thread: "t1")
        XCTAssertEqual(page.map(\.id), [1])
        XCTAssertEqual(page.first?.payload.text, "written before the suspend")
        // And a fresh write after the resume lands as before.
        p.text = "written after"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 3, at: 300, edited: false, reactions: [], payload: p)
        ])
        let again = await store.page(instance: instance, thread: "t1")
        XCTAssertEqual(again.count, 2)
        await store.clear(instance: instance)
    }

    // The FTS index is keyed by the messages rowid: re-upserting (an edit)
    // must leave exactly one hit carrying the new text, and the old text
    // must stop matching.
    func testEditReindexesSearch() async {
        let store = MessageStore.shared
        let instance = "test-\(UUID().uuidString)"
        var p = MessagePayload()
        p.text = "the original phrasing"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 1, at: 100, edited: false, reactions: [], payload: p)
        ])
        p.text = "the rewritten phrasing"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 1, at: 100, edited: true, reactions: [], payload: p)
        ])
        let hits = await store.search(instance: instance, query: "rewritten")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.message.payload.text, "the rewritten phrasing")
        let stale = await store.search(instance: instance, query: "original")
        XCTAssertTrue(stale.isEmpty)
        await store.clear(instance: instance)
    }

    // clear() must take the FTS rows with the messages — a hit surviving a
    // sign-out would leak another instance's text into search.
    func testClearDropsSearchIndex() async {
        let store = MessageStore.shared
        let instance = "test-\(UUID().uuidString)"
        var p = MessagePayload()
        p.text = "ephemeral zanzibar content"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 1, at: 100, edited: false, reactions: [], payload: p)
        ])
        await store.clear(instance: instance)
        let hits = await store.search(instance: instance, query: "zanzibar")
        XCTAssertTrue(hits.isEmpty)
    }
}
