import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The in-process Mac feed harness: the REAL NativeFeedView, mounted in an
// off-screen window over a fake ChatFeedModel, observed black-box through the
// NSScrollView SwiftUI hosts it in. The feed's self-correcting scroll loops
// (NativeFeedView: pinUntilSettled / settleBottomGently / restoreUntilSettled)
// are where every "pane jumping" report has lived, and none of them was
// testable before this — the iOS twin (LChatFeedTests) covers the UIKit
// container only. Born from the tall-arrival jolt, 2026-09-02; the base class
// split out when the revealed-feed tests joined the arrival ones (2026-09-03).
//
// Off-screen means exactly that (the window sits at -12000,-12000), but the
// HOST app still launches: run through `./tools/dev test macfeed`, which gives
// it an isolated identity — own bundle id + LChatMac-Demo.entitlements, so an
// empty keychain and never the signed-in spaces.
//
// Every assertion here is about the OFFSET: where the visible rect's top rests
// in document points (grows scrolling down). "Never rises" is the no-jolt
// claim; "rests at endOffset" is the flush claim. Reading it off the
// NSScrollView keeps the tests honest about what the reader would see, rather
// than about which loop ran.
@MainActor
class MacFeedTestCase: XCTestCase {

    // The environment knobs the feed reads that a test may turn after the
    // mount — today only the Text Size (the View-menu ⌘+/⌘− ladder), which
    // re-lays every row at once.
    final class Knobs: ObservableObject {
        @Published var fontSize: CGFloat = 15
    }

    struct FeedHost: View {
        @ObservedObject var knobs: Knobs
        let feed: AnyView
        var body: some View {
            feed.environment(\.chatFontSize, knobs.fontSize)
        }
    }

    let knobs = Knobs()
    var window: NSWindow?

    // 🤖 Which container a class is about: nil = whichever ships (the table).
    // Behaviour tests read the transcript black-box, so they judge any
    // container; `TEST_RUNNER_FEED_ENGINE=stack ./tools/dev test macfeed` runs
    // them against the SwiftUI stack, while it's still the way back. A class
    // about the stack's own machinery (its render window, its pin loops)
    // overrides this with false.
    var containerUnderTest: Bool? {
        ProcessInfo.processInfo.environment["FEED_ENGINE"] == "stack" ? false : nil
    }

    override func setUp() {
        super.setUp()
        NativeFeedView._testForceTable = containerUnderTest
    }

    override func tearDown() {
        retireWindow()
        NativeFeedView._testForceTable = nil
        super.tearDown()
    }

    // 🤖 Unmount the feed, not just hide it: an ordered-out window keeps its
    // NativeFeedView alive — event monitors, settle loops and all — for the
    // rest of the test process, and the scale tests mount dozens of them.
    func retireWindow() {
        window?.contentView = nil
        window?.orderOut(nil)
        window = nil
    }

    // ---- content -------------------------------------------------------

    // Timestamps a minute apart by id — clamped, because an optimistic send's
    // synthetic id (1 << 62) would overflow the arithmetic and trap.
    func message(_ id: Int64, _ text: String, mine: Bool = false) -> ChatFeedModel.Message {
        ChatFeedModel.Message(id: id, name: mine ? "Paul" : "Eleven", text: text,
                              mine: mine, at: 1_700_000_000 + min(id, 100_000) * 60,
                              edited: false)
    }

    // A wall of text: a long reply, a pasted paragraph — a row that
    // materialises far taller than the lazy stack's estimate.
    func wall(lines: Int) -> String {
        String(repeating: "A long line of chat that wraps and wraps across the bubble. ",
               count: lines)
    }

    // Sixty ordinary rows: enough history that the top of loaded history sits
    // thousands of points above the fold — a jolt there is unmistakable.
    func history() -> [ChatFeedModel.Message] {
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

    func makeModel(_ messages: [ChatFeedModel.Message]) -> (ChatFeedModel, ChatThread) {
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

    // ---- the window ----------------------------------------------------

    // Mounts the feed and pumps until its opening pin has revealed it — the
    // offset resting at the content's end.
    // 🤖 `instance` turns on the per-space features (scroll memory among
    // them) — nil keeps the mount minimal, as most tests want.
    func mount(_ model: ChatFeedModel, _ thread: ChatThread, app: MacAppState? = nil, width: CGFloat = 520,
               instance: SavedInstance? = nil) -> NSScrollView {
        let app = app ?? MacAppState()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [],
                                  instance: instance, app: app,
                                  mentionAvatar: { _ in nil })
            .environmentObject(app)
        let host = NSHostingView(rootView: FeedHost(knobs: knobs, feed: AnyView(feed)))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: width, height: 640),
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

    // The composer band is a bottom safeAreaInset, so it moves the scroll
    // view's own height (measured — see FeedGeometry.lastRowIsFlush). A test
    // can't type into the composer, but it can move the viewport the same way
    // the band does: resize the window. Negative = the band grew (a draft
    // wrapping a line, a staged photo); positive = it shrank (the draft
    // cleared on send).
    func resizeWindow(by dy: CGFloat) {
        guard let window else { return XCTFail("no window") }
        var size = window.contentView?.frame.size ?? .zero
        size.height += dy
        window.setContentSize(size)
    }

    func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    // Pumps for `seconds`, recording the offset's excursion — the no-jolt
    // claim is "lowest never fell far below where it started".
    @discardableResult
    func watch(_ sv: NSScrollView, _ seconds: TimeInterval) -> (lowest: CGFloat, highest: CGFloat) {
        var lowest = offset(sv), highest = lowest
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            lowest = min(lowest, offset(sv))
            highest = max(highest, offset(sv))
        }
        return (lowest, highest)
    }

    // The tallest NSScrollView in the hierarchy — the transcript. (The pane
    // hosts smaller ones too: the composer's typeahead drop-up, a thread pane.)
    static func feedScrollView(in root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, s.frame.height > (best?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        walk(root)
        return best
    }

    // ---- the offset ----------------------------------------------------

    // The visible rect's top, in document points (grows scrolling down).
    func offset(_ sv: NSScrollView) -> CGFloat { sv.contentView.bounds.origin.y }

    // Where the offset rests with the newest row flush against the bottom
    // edge: the document's end less the clip height, plus the bottom inset
    // SwiftUI's safeAreaInset (the composer band) applies to the scroll view.
    // Measured in the off-screen probe this harness grew from: offset 3460
    // against docH 3898, clip 500, inset 68.
    func endOffset(_ sv: NSScrollView) -> CGFloat {
        (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + sv.contentInsets.bottom
    }

    // The reader scrolling back — a programmatic scroll of the clip view, the
    // way AppKit itself moves it. It stamps no reader input (the feed's
    // monitors watch NSEvents), so it is a POSITION, not a live gesture: the
    // loops see a reader who scrolled up a while ago and has settled.
    func scrollUp(_ sv: NSScrollView, by dy: CGFloat) {
        var origin = sv.contentView.bounds.origin
        origin.y -= dy
        sv.contentView.scroll(to: origin)
        sv.reflectScrolledClipView(sv.contentView)
    }
}
