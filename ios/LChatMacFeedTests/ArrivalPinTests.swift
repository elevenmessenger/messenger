import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 In-process Mac feed tests: the REAL NativeFeedView, mounted in an
// off-screen window over a fake ChatFeedModel, observed black-box through the
// NSScrollView SwiftUI hosts it in. The feed's self-correcting scroll loops
// (NativeFeedView: pinUntilSettled / settleBottomGently / restoreUntilSettled)
// are where every "pane jumping" report has lived, and none of them was
// testable before this — the iOS twin (LChatFeedTests) covers the UIKit
// container only. Born from the tall-arrival jolt, 2026-09-02.
//
// Off-screen means exactly that (the window sits at -12000,-12000), but the
// HOST app still launches: run through `./tools/dev test macfeed`, which gives
// it an isolated identity — own bundle id + LChatMac-Demo.entitlements, so an
// empty keychain and never the signed-in spaces.
@MainActor
final class ArrivalPinTests: XCTestCase {

    private var window: NSWindow?

    override func tearDown() {
        window?.orderOut(nil)
        window = nil
        super.tearDown()
    }

    // ---- harness --------------------------------------------------------

    private func message(_ id: Int64, _ text: String, mine: Bool = false) -> ChatFeedModel.Message {
        ChatFeedModel.Message(id: id, name: mine ? "Paul" : "Eleven", text: text,
                              mine: mine, at: 1_700_000_000 + id * 60, edited: false)
    }

    // Sixty ordinary rows: enough history that the top of loaded history sits
    // thousands of points above the fold — a jolt there is unmistakable.
    private func history() -> [ChatFeedModel.Message] {
        (0..<60).map { i in
            let text: String
            switch i % 4 {
            case 0: text = "Did you see the thing about the thing? Unbelievable scenes."
            case 1: text = "On my way 👍"
            case 2: text = "Bring snacks — and maybe drinks, if the shop's still open."
            default: text = "Message number \(i) with a bit of ordinary text in it"
            }
            return message(420 + Int64(i), text, mine: i % 3 == 0)
        }
    }

    private func makeModel(_ messages: [ChatFeedModel.Message]) -> (ChatFeedModel, ChatThread) {
        let inst = SavedInstance(origin: "https://example.invalid",
                                 deviceToken: "tok", screenName: "Paul",
                                 userPub: "", userPriv: "")
        let thread = ChatThread(id: "t1", kind: "dm", title: "Eleven",
                                preview: "", lastAt: 0, unread: false,
                                pinned: false, hidden: false,
                                members: [], threadKeyB64: "")
        let model = ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
        model._testInject(messages: messages)
        return (model, thread)
    }

    // Mounts the feed and pumps until its opening pin has revealed it — the
    // offset resting at the content's end.
    private func mount(_ model: ChatFeedModel, _ thread: ChatThread) -> NSScrollView {
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [],
                                  mentionAvatar: { _ in nil })
            .environmentObject(MacAppState())
        let host = NSHostingView(rootView: AnyView(feed))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 520, height: 640),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(2.0)
        guard let sv = Self.feedScrollView(in: host) else {
            XCTFail("no NSScrollView under the feed's hosting view")
            fatalError()
        }
        return sv
    }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    // The tallest NSScrollView in the hierarchy — the transcript. (The pane
    // hosts smaller ones too: the composer's typeahead drop-up, a thread pane.)
    private static func feedScrollView(in root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, s.frame.height > (best?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        walk(root)
        return best
    }

    // The visible rect's top, in document points (grows scrolling down).
    private func offset(_ sv: NSScrollView) -> CGFloat { sv.contentView.bounds.origin.y }

    // Where the offset rests with the newest row flush against the bottom
    // edge: the document's end less the clip height, plus the bottom inset
    // SwiftUI's safeAreaInset (the composer band) applies to the scroll view.
    // Measured in the off-screen probe this harness grew from: offset 3460
    // against docH 3898, clip 500, inset 68.
    private func endOffset(_ sv: NSScrollView) -> CGFloat {
        (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + sv.contentInsets.bottom
    }

    // ---- tests ----------------------------------------------------------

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
        let tall = String(repeating: "A long line of chat that wraps and wraps across the bubble. ",
                          count: 40)
        model._testInject(messages: model.messages + [message(999, tall)])

        var lowest = before
        let until = Date().addingTimeInterval(1.6)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            lowest = min(lowest, offset(sv))
        }
        XCTAssertGreaterThan(lowest, before - 100,
                             "the offset went \(Int(before - lowest))pt up-feed during the arrival — the top-of-history jolt")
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

        let tall = String(repeating: "A long line of chat that wraps and wraps across the bubble. ",
                          count: 30)
        let burst: [ChatFeedModel.Message] = [
            message(990, "First of a few"),
            message(991, tall),
            message(992, "Then a short one", mine: true),
            message(993, tall),
            message(994, "And the last 👍"),
        ]
        model._testInject(messages: model.messages + burst)

        var lowest = before
        let until = Date().addingTimeInterval(1.6)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            lowest = min(lowest, offset(sv))
        }
        XCTAssertGreaterThan(lowest, before - 100,
                             "the offset went \(Int(before - lowest))pt up-feed during the burst — the top-of-history jolt")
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
