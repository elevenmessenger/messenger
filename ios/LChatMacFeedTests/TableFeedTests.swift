import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The REAL NativeFeedView with the table container switched on
// (NativeFeedView._testForceTable): the arrival/pin scenarios the stack's
// tests guard (ArrivalPinTests, RevealedFeedTests), held to the same bar on
// the table, plus the counts the table makes possible. Harness:
// MacFeedHarness; table contract on its own: FeedTableTests.
@MainActor
final class TableFeedTests: MacFeedTestCase {

    override func setUp() {
        super.setUp()
        NativeFeedView._testForceTable = true
        FeedTableCoordinator._testForgetHeights()
    }

    override func tearDown() {
        NativeFeedView._testForceTable = nil
        super.tearDown()
    }

    func testOpensAtTheNewestRow() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        XCTAssertTrue(sv.documentView is NSTableView, "the table container is mounted")
        XCTAssertGreaterThan(offset(sv), 1000, "sixty rows overflow the viewport")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // The arrival gate: one row built, flush at once — no verify loop.
    func testArrivalBuildsOneRowAndLandsFlush() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        FeedTableCoordinator._testRowsBuilt = 0
        FeedTableCoordinator._testRowsMeasured = 0

        model._testInject(messages: model.messages + [message(999, "Just landed")])
        pump(0.2)

        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 1, "only the new row is measured")
        XCTAssertLessThanOrEqual(FeedTableCoordinator._testRowsBuilt, 2,
                                 "the new row (and at most its neighbour's regroup) is drawn")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    func testTallArrivalLandsFlushWithoutGoingUpFeed() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = offset(sv)

        model._testInject(messages: model.messages + [message(999, wall(lines: 40))])
        let seen = watch(sv, 0.6)

        XCTAssertGreaterThanOrEqual(seen.lowest, before - 1, "the offset never heads up-feed")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // Someone else's message never moves a reader who has scrolled back.
    func testArrivalLeavesAReaderInHistoryAlone() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        scrollUp(sv, by: 1200)
        pump(0.2)
        let before = offset(sv)

        model._testInject(messages: model.messages + [message(999, "Not for you right now")])
        pump(0.3)

        XCTAssertEqual(offset(sv), before, accuracy: 1)
    }

    // Your own message always brings you to the newest row.
    func testOwnMessageBringsAReaderInHistoryDown() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        scrollUp(sv, by: 1200)
        pump(0.2)

        model._testInject(messages: model.messages + [message(999, "Mine", mine: true)])
        pump(0.3)

        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // The bug #1593 fixed, at the container: our own send's echo swaps the
    // server id in under the same row. The table sees the same row identity,
    // so it inserts nothing and redraws at most that one row.
    func testSendEchoRedrawsInPlace() {
        var hist = history()
        var pending = message(1 << 62, "On my way", mine: true)
        pending.cid = "c1"
        pending.pending = true
        hist.append(pending)
        let (model, thread) = makeModel(hist)
        let sv = mount(model, thread)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        let rows = table.numberOfRows
        FeedTableCoordinator._testRowsBuilt = 0

        var confirmed = message(999, "On my way", mine: true)
        confirmed.originID = 1 << 62
        model._testInject(messages: history() + [confirmed])
        pump(0.2)

        XCTAssertEqual(table.numberOfRows, rows, "no row inserted or removed")
        XCTAssertLessThanOrEqual(FeedTableCoordinator._testRowsBuilt, 1, "at most the confirmed row redraws")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // Step 6's gate: an arrival through the live fold builds ONE row key —
    // the container patches its items from the model's change log instead of
    // rebuilding and comparing a key per loaded row (the profiled cost).
    func testLiveArrivalBuildsOneRowKey() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        FeedTableRows._testKeysBuilt = 0
        FeedTableCoordinator._testRowsMeasured = 0

        model._testFoldLive(message(999, "Live, through the fold"))
        pump(0.2)

        XCTAssertEqual(FeedTableRows._testKeysBuilt, 1, "one key for the one new row")
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 1)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // The control: a publish the log can't vouch for rebuilds every key —
    // the patch path is a proven skip, never a guess.
    func testAWholesalePublishRebuildsEveryKey() {
        let (model, thread) = makeModel(history())
        _ = mount(model, thread)
        FeedTableRows._testKeysBuilt = 0

        model._testInject(messages: model.messages + [message(999, "Injected wholesale")])
        pump(0.2)

        XCTAssertEqual(FeedTableRows._testKeysBuilt, model.feedMessages.count)
    }

    // A link card loads a beat after its message lands, growing the row: the
    // table re-measures it and a following reader stays flush.
    func testLinkCardGrowthStaysFlush() {
        let (model, thread) = makeModel(history())
        model._testUnfurlFetch = { url in
            try? await Task.sleep(nanoseconds: 150_000_000)
            return LinkPreview(url: url, title: "A story worth reading",
                               description: "Three paragraphs of standfirst that wrap under the title.",
                               imageURL: URL(string: "https://example.invalid/story.jpg"))
        }
        let sv = mount(model, thread)
        let docBefore = sv.documentView?.frame.height ?? 0

        model._testInject(messages: model.messages
                          + [message(999, "Read this https://example.invalid/story when you get a minute")])
        pump(1.2)

        XCTAssertGreaterThan(sv.documentView?.frame.height ?? 0, docBefore + 120,
                             "the card never grew the row — the test lost its subject")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // The composer growing (a staged photo, a wrapped draft) shortens the
    // viewport; a reader at the bottom stays there.
    func testComposerGrowthKeepsTheNewestRowFlush() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        resizeWindow(by: -120)
        pump(0.3)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }
}

