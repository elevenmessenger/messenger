import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The rule the feed lives by, tested from the outside: a REVEALED feed with
// rows on screen never moves up-feed by its own hand. Whatever the trigger —
// an own send, a Text Size change, a keystroke moving the composer band while
// an arrival is still settling — the offset may only go down (toward the
// newest message) or stay put. James, 2026-09-03: "typing that message
// scrolled me all the way back up here" — the heavy pin loop, entered on a
// visible pane, jolting to the top of loaded history on its first failed
// verify, and a keystroke's band-resize loop then stranding the feed there.
// Harness: MacFeedHarness.
@MainActor
final class RevealedFeedTests: MacFeedTestCase {

    func testReplyColumnWidthsStayWithinAvailableSpace() {
        for width: CGFloat in [0, 360, 600, 719, 720, 900, 1200, 1800] {
            let split = NativeFeedView.columnWidths(available: width, hasDock: true)
            XCTAssertEqual(split.feed + split.dock + (split.feed > 0 ? 1 : 0), width, accuracy: 0.01)
            if width < 720 {
                XCTAssertEqual(split.feed, 0)
            } else {
                XCTAssertGreaterThanOrEqual(split.feed, 360)
                XCTAssertGreaterThanOrEqual(split.dock, 320)
            }
            XCTAssertEqual(NativeFeedView.columnWidths(available: width, hasDock: false).feed, width)
        }
    }

    func testOpeningReplyDockDoesNotExpandOrOverlapTheFeed() {
        let previousTheme = UserDefaults.standard.object(forKey: "nativeTheme")
        UserDefaults.standard.set("gather", forKey: "nativeTheme")
        defer {
            if let previousTheme { UserDefaults.standard.set(previousTheme, forKey: "nativeTheme") }
            else { UserDefaults.standard.removeObject(forKey: "nativeTheme") }
        }
        let (model, thread) = makeModel([message(1, wall(lines: 6))])
        let app = MacAppState()
        _ = mount(model, thread, app: app, width: 1000)
        app.replyInThreadLatestTick += 1
        pump(1.5)
        guard let content = window?.contentView else { return XCTFail("missing window") }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        // 🤖 The column-sized scroll views ON SCREEN, in window points. A
        // hidden column may stay mounted (the feed keeps its state while a
        // narrow window gives the dock everything) — what must never happen
        // is a hidden one still occupying part of the window, as the
        // zero-width feed column did (its ScrollView's minimum width centred
        // over the dock's leading edge).
        func columns() -> [CGRect] {
            scrolls(content).filter { $0.frame.height > 150 && $0.frame.width > 100 }
                .map { $0.convert($0.bounds, to: content) }
                .filter { $0.intersection(content.bounds).width > 1 }
                .sorted { $0.minX < $1.minX }
        }
        let wide = columns()
        XCTAssertEqual(wide.count, 2)
        guard wide.count == 2 else { return }
        XCTAssertGreaterThanOrEqual(wide[0].minX, -1)
        XCTAssertLessThanOrEqual(wide[0].maxX, wide[1].minX + 1)
        XCTAssertLessThanOrEqual(wide[1].maxX, content.bounds.maxX + 1)
        window?.setContentSize(NSSize(width: 600, height: 640))
        pump(1)
        let narrow = columns()
        XCTAssertEqual(narrow.count, 1, "Narrow windows show the replies at full width (columns on screen: \(narrow))")
        XCTAssertEqual(narrow.first?.minX ?? -99, 0, accuracy: 1, "the reply column starts at the window's edge")
    }

    // A Text Size change re-lays every row at once — the content grows by
    // hundreds of points under a stale offset, so the newest row sits well
    // below the fold and the first verify fails. That trigger ran the heavy
    // loop directly: on a revealed pane, a full-height jump to the top of
    // history and back. Through the one entry point it is the gentle loop's
    // nudge-and-pin — the offset never rises, the row lands flush. The newest
    // row is a wall of text: a row growing INSIDE the lazy stack is what
    // leaves the content size stale (measured, #1513), the shape a plain
    // scrollTo(bottom) cannot land and the jolt was the answer to.
    func testTextSizeChangeNeverJoltsToTop() {
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 40))])
        knobs.fontSize = 11
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12,
                       "the feed opens pinned at the newest row (offset \(before), end \(endOffset(sv)))")
        XCTAssertGreaterThan(before, 1000, "sixty rows put the top of history well out of reach")

        knobs.fontSize = 16

        let seen = watch(sv, 1.8)
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed on the Text Size change — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the newest row is flush at the new size (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    func testTextSizeDecreaseKeepsNewestMessageAtBottom() {
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 40))])
        knobs.fontSize = 16
        let sv = mount(model, thread)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12)

        knobs.fontSize = 11
        pump(1.8)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12)
    }

    func testTextSizeChangeDoesNotPullScrollbackToNewestMessage() {
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 40))])
        knobs.fontSize = 11
        let sv = mount(model, thread)
        scrollUp(sv, by: 1600)
        pump(0.3)

        knobs.fontSize = 16
        pump(1.8)
        XCTAssertGreaterThan(endOffset(sv) - offset(sv), 500,
                             "changing text size must not pull a history reader to the bottom")
    }

    func testGatherHidesOnlyMarkedMembershipNotices() throws {
        for payload in [#"{"text":"Someone added Alex","join":["alex"],"action":true}"#,
                        #"{"text":"Someone left","left":true,"action":true}"#] {
            var notice = message(900, "membership notice")
            notice.raw = try JSONDecoder().decode(MessagePayload.self, from: Data(payload.utf8))
            XCTAssertFalse(NativeFeedView.showsMessage(notice, themeName: "gather"))
            XCTAssertTrue(NativeFeedView.showsMessage(notice, themeName: "classic"))
        }
        var action = message(901, "Alex left a note")
        action.action = true
        XCTAssertTrue(NativeFeedView.showsMessage(action, themeName: "gather"))
        XCTAssertTrue(NativeFeedView.showsMessage(message(902, "I joined yesterday"), themeName: "gather"))
    }

    func testGatherPinsToLastVisibleMessageAfterMembershipNotice() {
        let previousTheme = UserDefaults.standard.object(forKey: "nativeTheme")
        UserDefaults.standard.set("gather", forKey: "nativeTheme")
        defer {
            if let previousTheme { UserDefaults.standard.set(previousTheme, forKey: "nativeTheme") }
            else { UserDefaults.standard.removeObject(forKey: "nativeTheme") }
        }
        var notice = message(901, "Alex left")
        notice.action = true
        notice.raw.left = true
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 40)), notice])
        knobs.fontSize = 11
        let sv = mount(model, thread)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12)
        knobs.fontSize = 16
        pump(1.8)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "a hidden notice must not become the bottom-scroll target")
    }

    // The rule itself, under duress. The pin verify is forced to fail three
    // times (the harness seam — an idle process cannot make a row land past
    // its estimate on cue, and that failed first verify is the measured
    // trigger of every jolt report); a Text Size change then enters the pin
    // machinery on a revealed feed. Before: that trigger ran the heavy loop,
    // whose failed verify jolted to the top of loaded history — a
    // full-height jump up and back, on a pane the reader was looking at.
    // Now: the entry hands a revealed feed to the gentle loop, whose failed
    // verify is a layout nudge — the offset never rises, and the row lands.
    func testForcedVerifyFailuresNeverJoltARevealedFeed() {
        NativeFeedView._testForceTable = false // the stack's pin loops
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12)
        XCTAssertGreaterThan(before, 1000, "sixty rows put the top of history well out of reach")

        NativeFeedView._testVerifyFailures = 3
        defer { NativeFeedView._testVerifyFailures = 0 }
        knobs.fontSize = 16

        let seen = watch(sv, 1.8)
        XCTAssertEqual(NativeFeedView._testVerifyFailures, 0, "the forced failures were all consumed — the loop ran")
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed on a failed verify — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the newest row is flush once the verifies pass (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    // James's flow, shape for shape: a two-line draft has grown the band; the
    // send folds an optimistic copy (an own send — always followed), the echo
    // swaps its synthetic id for the server's a beat later (a second arrival,
    // same row), and the draft clearing shrinks the band back (a viewport
    // resize). Three triggers inside 200ms, each of which used to be able to
    // start a loop beside — or on top of — the last. The offset must never
    // head up-feed, and the sent message must end flush.
    func testOwnSendEchoWithDraftClearLandsFlush() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        resizeWindow(by: -44) // a draft wrapped to a second line
        pump(0.6)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the band-resize pin landed (offset \(offset(sv)), end \(endOffset(sv)))")
        let before = offset(sv)

        var pending = message(1 << 62, "I'm attempting to import a backup of my actual production "
                              + "data into the beta, an instance running on the new box — "
                              + "the export is three hundred meg and the import keeps stalling",
                              mine: true)
        pending.pending = true
        pending.cid = "c1"
        model._testInject(messages: model.messages + [pending])
        pump(0.15)

        var confirmed = pending
        confirmed.id = 1000
        confirmed.pending = false
        confirmed.cid = nil
        model._testInject(messages: Array(model.messages.dropLast()) + [confirmed])
        resizeWindow(by: 44) // the draft cleared

        let seen = watch(sv, 1.6)
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed across the send — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the sent message is flush after the echo and the draft clearing (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    // A keystroke while a tall arrival is still settling: the draft wraps a
    // line, the band grows, and the band-resize loop takes the generation
    // from the arrival's loop mid-landing. Its gate must give the same answer
    // the arrival's did — the reader has not moved the feed — rather than
    // re-read the new, tall row (a bubble below the fold) as "scrolled away"
    // and leave it behind the band.
    func testBandResizeDuringTallArrivalLandsFlush() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12)

        model._testInject(messages: model.messages + [message(999, wall(lines: 40))])
        pump(0.08)
        resizeWindow(by: -22) // the draft wrapped a line

        let seen = watch(sv, 1.6)
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the tall arrival is flush after the keystroke (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    // The other direction of the same gate: a reader who has scrolled up INTO
    // a tall newest message (re-reading a long reply, a screenful above its
    // end) is not "at the bottom". The arrival handler read the row's TOP —
    // on screen, so "near" — and pulled them down to every arrival. The
    // shared reading is the row's BOTTOM within slack, and it leaves them
    // where they are.
    func testArrivalLeavesAReaderInsideATallNewestMessage() {
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 60))])
        let sv = mount(model, thread)
        let end = offset(sv)
        XCTAssertEqual(end, endOffset(sv), accuracy: 12)

        scrollUp(sv, by: 600)
        pump(0.5)
        let reading = offset(sv)
        XCTAssertEqual(reading, end - 600, accuracy: 12, "the scroll-up took")

        model._testInject(messages: model.messages + [message(999, "ping")])
        pump(1.5)
        XCTAssertEqual(offset(sv), reading, accuracy: 40,
                       "the arrival moved a reader inside a tall message by \(Int(offset(sv) - reading))pt")
    }
}
