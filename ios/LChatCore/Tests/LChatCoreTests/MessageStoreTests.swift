import XCTest
@testable import LChatCore

// 🤖 Round-trips for the local message store: upsert → page, live-echo merge
// (bare echo must not clobber reactions), delete, and FTS search.
final class MessageStoreTests: XCTestCase {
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
}
