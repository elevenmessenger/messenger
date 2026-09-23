import XCTest
@testable import LChatCore

// 🤖 The feed-mount integrity poll's throttle: a chat switch rebuilds the Mac
// feed, and each rebuild used to run the whole network poll.
final class PollThrottleTests: XCTestCase {

    func testOncePerIntervalPerKey() {
        var t = PollThrottle(interval: 60)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(t.shouldRun("a", now: t0))
        // Switches inside the minute ride the last poll.
        XCTAssertFalse(t.shouldRun("a", now: t0.addingTimeInterval(1)))
        XCTAssertFalse(t.shouldRun("a", now: t0.addingTimeInterval(59.9)))
        // Another instance keeps its own slot.
        XCTAssertTrue(t.shouldRun("b", now: t0.addingTimeInterval(1)))
        // A minute on, the next mount polls again (and restarts the window).
        XCTAssertTrue(t.shouldRun("a", now: t0.addingTimeInterval(60)))
        XCTAssertFalse(t.shouldRun("a", now: t0.addingTimeInterval(90)))
    }

    // A failed poll releases its slot; a forced run takes one.
    func testReleaseAndMarkRun() {
        var t = PollThrottle(interval: 60)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(t.shouldRun("a", now: t0))
        t.release("a")
        XCTAssertTrue(t.shouldRun("a", now: t0.addingTimeInterval(1)))
        t.markRun("b", now: t0)
        XCTAssertFalse(t.shouldRun("b", now: t0.addingTimeInterval(30)))
    }
}
