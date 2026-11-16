import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 Arrivals on a revealed feed: each shape lands flush, and the offset never
// heads up-feed on the way (the top-of-history jolt). The bugs below were the
// SwiftUI stack's (since deleted — a lazy stack's height estimates and its pin
// loops); the tests read only the offset, so they hold the table to the same
// bar. Harness: MacFeedHarness.
@MainActor
final class ArrivalPinTests: MacFeedTestCase {

    // The reported bug (2026-09-02): a message landing while the reader sat at
    // the bottom, whose row materialises taller than the lazy stack estimated
    // (a photo, a long reply, a link card), failed the pin's first verify — and
    // the heavy loop's rescue jolted the feed to the TOP of loaded history
    // before pinning back. Visible as "the pane jumping" whenever such a
    // message arrived with the app in the background. The gentle loop must
    // land it without the offset ever heading up-feed.
    func testTallArrivalNeverJoltsToTop() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12,
                       "the feed opens pinned at the newest row (offset \(before), end \(endOffset(sv)))")
        XCTAssertGreaterThan(before, 1000, "sixty rows put the top of history well out of reach")

        // A tall arrival: forty-odd lines of reply.
        model._testInject(messages: model.messages + [message(999, wall(lines: 40))])

        let seen = watch(sv, 1.6)
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed during the arrival — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the newest row is flush after the arrival (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    // The faithful shape of the bug: a message with a link lands and pins
    // flush, then its preview card loads a beat later and grows the row past
    // the fold. After a row grows INSIDE the lazy stack, the scroll view's
    // content size is stale and every plain scrollTo(bottom) is a no-op — the
    // heavy loop's +0.2s recheck saw the row off the fold, its re-pin did
    // nothing, and its failed verify jolted the feed to the top of history
    // before landing it (a full-height jump up and back). The gentle path's
    // layout nudge must land the card flush with the offset never rising.
    func testLinkCardGrowthNeverJoltsToTop() {
        let (model, thread) = makeModel(history())
        model._testUnfurlFetch = { url in
            try? await Task.sleep(nanoseconds: 150_000_000)
            return LinkPreview(url: url, title: "A story worth reading",
                               description: "Three paragraphs of standfirst that wrap under the title.",
                               imageURL: URL(string: "https://example.invalid/story.jpg"))
        }
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12)

        model._testInject(messages: model.messages
                          + [message(999, "Read this https://example.invalid/story when you get a minute")])

        var lowest = before
        var grew = false
        let docBefore = sv.documentView?.frame.height ?? 0
        let until = Date().addingTimeInterval(2.0)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            lowest = min(lowest, offset(sv))
            if (sv.documentView?.frame.height ?? 0) > docBefore + 120 { grew = true }
        }
        XCTAssertTrue(grew, "the preview card never grew the row — the test lost its subject")
        XCTAssertGreaterThan(lowest, before - 100,
                             "the offset went \(Int(before - lowest))pt up-feed while the card landed — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the card is flush after loading (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    // A burst folded in one publish — a reconnect's catch-up, a bot's several
    // replies landing together — appends rows the lazy stack has only
    // estimated when the pin computes. The off-screen probe landed such a pin
    // a whole row short or long; the verify then failed on the first try.
    func testBurstArrivalNeverJoltsToTop() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = offset(sv)
        XCTAssertEqual(before, endOffset(sv), accuracy: 12)

        let burst: [ChatFeedModel.Message] = [
            message(990, "First of a few"),
            message(991, wall(lines: 30)),
            message(992, "Then a short one", mine: true),
            message(993, wall(lines: 30)),
            message(994, "And the last 👍"),
        ]
        model._testInject(messages: model.messages + burst)

        let seen = watch(sv, 1.6)
        XCTAssertGreaterThan(seen.lowest, before - 100,
                             "the offset went \(Int(before - seen.lowest))pt up-feed during the burst — the top-of-history jolt")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "the newest row is flush after the burst (offset \(offset(sv)), end \(endOffset(sv)))")
    }

    // The ordinary case must keep working: a short arrival lands flush.
    func testShortArrivalLandsFlush() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        model._testInject(messages: model.messages + [message(999, "Sounds good — see you there.")])
        pump(1.2)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                       "offset \(offset(sv)) vs end \(endOffset(sv))")
    }
}
