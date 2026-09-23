import XCTest
@testable import LChatCore

// 🤖 The feed-mount integrity poll's throttle: a chat switch rebuilds the Mac
// feed, and each rebuild used to run the whole network poll.
final class PollThrottleTests: XCTestCase {

    func testOncePerIntervalPerKey() {
        var t = PollThrottle(interval: 60)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNotNil(t.shouldRun("a", now: t0))
        // Switches inside the minute ride the last poll.
        XCTAssertNil(t.shouldRun("a", now: t0.addingTimeInterval(1)))
        XCTAssertNil(t.shouldRun("a", now: t0.addingTimeInterval(59.9)))
        // Another instance keeps its own slot.
        XCTAssertNotNil(t.shouldRun("b", now: t0.addingTimeInterval(1)))
        // A minute on, the next mount polls again (and restarts the window).
        XCTAssertNotNil(t.shouldRun("a", now: t0.addingTimeInterval(60)))
        XCTAssertNil(t.shouldRun("a", now: t0.addingTimeInterval(90)))
    }

    // A failed poll releases its slot; a forced run takes one.
    func testReleaseAndMarkRun() {
        var t = PollThrottle(interval: 60)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let slot = t.shouldRun("a", now: t0)!
        t.release("a", slot: slot)
        XCTAssertNotNil(t.shouldRun("a", now: t0.addingTimeInterval(1)))
        t.markRun("b", now: t0)
        XCTAssertNil(t.shouldRun("b", now: t0.addingTimeInterval(30)))
    }

    // An older run failing late must not delete a newer run's window.
    func testReleaseOnlyFreesTheSlotItsRunOwns() {
        var t = PollThrottle(interval: 60)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let older = t.markRun("a", now: t0)
        _ = t.markRun("a", now: t0.addingTimeInterval(5)) // newer, succeeded
        t.release("a", slot: older)
        XCTAssertNil(t.shouldRun("a", now: t0.addingTimeInterval(10)))
    }
}
