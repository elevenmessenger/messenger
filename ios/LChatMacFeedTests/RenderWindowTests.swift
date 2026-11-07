import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The render window (NativeFeedView.windowFloor): the feed lays out only
// the newest rows of a long loaded history, and widens back through the
// rest as the reader scrolls up — without the reader's spot moving. Most of
// the other suites' scenarios are sixty-odd rows, at or barely past the
// default window, so the pin, jolt and Text Size shapes that matter most are
// repeated here with a twenty-row window, where the seam sits well inside
// them. Harness: MacFeedHarness.
@MainActor
final class RenderWindowTests: MacFeedTestCase {
    override var containerUnderTest: Bool? { false } // the stack's render window

    override func tearDown() {
        NativeFeedView._testWindowRows = 60
        super.tearDown()
    }

    private func longHistory(_ n: Int) -> [ChatFeedModel.Message] {
        (0..<n).map { i in
            message(10_000 + Int64(i), "Message \(i) — a bit of ordinary chat that wraps once or so",
                    mine: i % 3 == 0)
        }
    }

    func testWindowFloorKeepsTheNewestRowsAndASavedAnchor() {
        let ids = (1...200).map { Int64($0) }
        XCTAssertNil(NativeFeedView.windowFloor(ids: ids, keeping: nil, rows: 200),
                     "a window as long as the history renders everything")
        XCTAssertEqual(NativeFeedView.windowFloor(ids: ids, keeping: nil, rows: 60), 141)
        XCTAssertEqual(NativeFeedView.windowFloor(ids: ids, keeping: 100, rows: 60), 80,
                       "an anchor above the window pulls the floor back, with a margin")
        XCTAssertEqual(NativeFeedView.windowFloor(ids: ids, keeping: 190, rows: 60), 141,
                       "an anchor inside the window changes nothing")
        XCTAssertNil(NativeFeedView.windowFloor(ids: ids, keeping: 5, rows: 60),
                     "an anchor near the start renders everything")
    }

    // A long loaded history opens with only the window laid out — the
    // document is a fraction of the all-rows one — and still pinned.
    func testOpenLaysOutOnlyTheWindow() {
        NativeFeedView._testWindowRows = Int.max
        let all = makeModel(longHistory(600))
        let allSV = mount(all.0, all.1)
        let allHeight = allSV.documentView?.frame.height ?? 0
        retireWindow()

        NativeFeedView._testWindowRows = 60
        let win = makeModel(longHistory(600))
        let sv = mount(win.0, win.1)
        let height = sv.documentView?.frame.height ?? 0
        XCTAssertLessThan(height, allHeight / 5,
                          "the windowed document (\(Int(height))pt) is not a fraction of all rows (\(Int(allHeight))pt)")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12, "the windowed feed opens pinned")
    }

    // Scrolling back to the window's top widens it in place: the document
    // grows above the reader, and the offset grows by the same amount, so
    // what they were reading stays where it was.
    func testScrollBackWidensWithoutMovingTheReader() {
        let (model, thread) = makeModel(longHistory(600))
        let sv = mount(model, thread)
        let heightBefore = sv.documentView?.frame.height ?? 0
        scrollUp(sv, by: offset(sv) - 150) // within the top-of-window trigger
        pump(0.1)
        let offsetBefore = offset(sv)
        pump(1.0)
        let grew = (sv.documentView?.frame.height ?? 0) - heightBefore
        XCTAssertGreaterThan(grew, 500, "the window never widened (document grew \(Int(grew))pt)")
        XCTAssertEqual(offset(sv) - offsetBefore, grew, accuracy: 30,
                       "the reader moved \(Int(offset(sv) - offsetBefore - grew))pt as the window widened")
    }

    // A saved scroll position far above the window: the opening floor
    // reaches back to keep it, and the feed opens there, not at the bottom.
    func testRestoreBelowTheDefaultWindowOpensAtTheSavedRow() {
        let (model, thread) = makeModel(longHistory(600))
        let inst = SavedInstance(origin: "https://example.invalid", deviceToken: "tok",
                                 screenName: "Paul", userPub: "", userPriv: "")
        let app = MacAppState()
        app.feedScrollAnchors[inst.id + "|" + thread.id] = .init(rowID: 10_300, fraction: 0.5)
        let sv = mount(model, thread, app: app, instance: inst)
        let fromEnd = endOffset(sv) - offset(sv)
        // Row 300 of 600 sits ~300 rows of history above the newest.
        XCTAssertGreaterThan(fromEnd, 5000,
                             "the restore landed only \(Int(fromEnd))pt above the bottom — not at the saved row")
    }

    // A jump (search hit, quote tap) to a loaded message below the floor
    // widens the window to take it in. (Whether the animated scroll then
    // lands is beyond an off-screen window; the widen is what's new here.)
    func testJumpBelowTheWindowWidensIt() {
        let (model, thread) = makeModel(longHistory(600))
        let app = MacAppState()
        let sv = mount(model, thread, app: app)
        let before = sv.documentView?.frame.height ?? 0
        app.nativeJump = .init(thread: thread.id, message: 10_100)
        pump(1.0)
        let grew = (sv.documentView?.frame.height ?? 0) - before
        XCTAssertGreaterThan(grew, 5000, "the window did not widen back to the jump target (grew \(Int(grew))pt)")
    }

    // ---- the seam inside the shapes that matter ------------------------
    // ArrivalPinTests / RevealedFeedTests scenarios, at a twenty-row window.

    func testTallArrivalLandsFlushInANarrowWindow() {
        NativeFeedView._testWindowRows = 20
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12)
        model._testInject(messages: model.messages + [message(999, wall(lines: 40))])
        let seen = watch(sv, 1.6)
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed during the arrival")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12, "the tall arrival is flush")
    }

    func testTextSizeChangeKeepsAScrolledBackReaderInANarrowWindow() {
        NativeFeedView._testWindowRows = 20
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 40))])
        knobs.fontSize = 11
        let sv = mount(model, thread)
        scrollUp(sv, by: 1600)
        pump(1.0) // long enough for a widen at the window's top to land
        knobs.fontSize = 16
        pump(1.8)
        XCTAssertGreaterThan(endOffset(sv) - offset(sv), 500,
                             "changing text size pulled a history reader to the bottom")
    }

    func testTextSizeDecreaseStaysFlushInANarrowWindow() {
        NativeFeedView._testWindowRows = 20
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 40))])
        knobs.fontSize = 16
        let sv = mount(model, thread)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12)
        knobs.fontSize = 11
        pump(1.8)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12)
    }
}
