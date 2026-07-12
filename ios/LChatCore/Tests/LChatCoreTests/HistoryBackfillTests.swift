import XCTest
@testable import LChatCore

// 🤖 The backfill walk's decision logic (#584) — mirrors the web's
// backfillCursor tests (test/store.test.mjs), so the two walkers can't drift:
// resume from the persisted watermark, seed when nothing is stored, and never
// re-walk a completed thread. Plus the store's mark round-trip.
final class HistoryBackfillTests: XCTestCase {
    func testCursorResumesFromWatermarkNotFromScratch() {
        XCTAssertEqual(HistoryBackfill.cursor(markOldest: 42, markComplete: false, oldestStored: 900), 42,
                       "interrupted walk continues at its mark")
        XCTAssertEqual(HistoryBackfill.cursor(markOldest: 0, markComplete: false, oldestStored: 900), 900,
                       "first walk starts at the oldest stored row")
        XCTAssertEqual(HistoryBackfill.cursor(markOldest: 0, markComplete: false, oldestStored: 0), 0,
                       "empty store → seed a recent page first")
    }

    func testCursorNeverRewalksACompletedThread() {
        XCTAssertNil(HistoryBackfill.cursor(markOldest: 1, markComplete: true, oldestStored: 900))
        XCTAssertNil(HistoryBackfill.cursor(markOldest: 0, markComplete: true, oldestStored: 0),
                     "empty-thread completion holds too")
    }

    func testMarkRoundTripAndOldestStored() async {
        let store = MessageStore.shared
        let instance = "test-\(UUID().uuidString)"

        var mark = await store.backfillMark(instance: instance, thread: "t1")
        XCTAssertEqual(mark.oldest, 0)
        XCTAssertFalse(mark.complete, "never-started thread reads (0, false)")

        await store.setBackfillMark(instance: instance, thread: "t1", oldest: 156, complete: false)
        mark = await store.backfillMark(instance: instance, thread: "t1")
        XCTAssertEqual(mark.oldest, 156)
        XCTAssertFalse(mark.complete)

        await store.setBackfillMark(instance: instance, thread: "t1", oldest: 6, complete: true)
        mark = await store.backfillMark(instance: instance, thread: "t1")
        XCTAssertEqual(mark.oldest, 6)
        XCTAssertTrue(mark.complete, "upsert replaces, never duplicates")

        var oldest = await store.oldestStoredId(instance: instance, thread: "t1")
        XCTAssertEqual(oldest, 0, "no rows stored yet")
        var p = MessagePayload()
        p.text = "hello"
        await store.upsert(instance: instance, thread: "t1", [
            .init(id: 40, at: 100, edited: false, reactions: [], payload: p),
            .init(id: 12, at: 90, edited: false, reactions: [], payload: p),
        ])
        oldest = await store.oldestStoredId(instance: instance, thread: "t1")
        XCTAssertEqual(oldest, 12)
    }

    func testProgressLabelNamesTheMonth() {
        // 2025-03-15 (UTC) — the label localises but always carries the year.
        let label = HistoryBackfill.progressLabel(1742000000)
        XCTAssertTrue(label.hasPrefix("Searching back to"), label)
        XCTAssertTrue(label.contains("2025"), label)
        XCTAssertEqual(HistoryBackfill.progressLabel(0), "Searching…")
    }
}
