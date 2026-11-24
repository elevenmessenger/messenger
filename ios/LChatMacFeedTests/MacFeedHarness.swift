import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The in-process Mac feed harness: the REAL NativeFeedView, mounted in an
// off-screen window over a fake ChatFeedModel, observed black-box through the
// transcript's NSScrollView (the AppKit table, FeedTableView). Born from the
// tall-arrival jolt, 2026-09-02, when the transcript was a SwiftUI stack with
// self-correcting scroll loops — where every "pane jumping" report lived; the
// tests read only the offset, so they carried over to the table unchanged
// (the iOS twin, LChatFeedTests, covers the UIKit container).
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

    override func setUp() {
        super.setUp()
        FeedTableCoordinator._testHops = []
    }

    // 🤖 What the table's own hop recorder saw during the test, in the log:
    // not every scenario promises stillness (Text Size re-wraps on purpose),
    // so the ones that do assert on it themselves.
    override func tearDown() {
        if !FeedTableCoordinator._testHops.isEmpty {
            // `./tools/dev test macfeed` prints these lines after the run.
            print("HOPS \(name): \(FeedTableCoordinator._testHops.joined(separator: " | "))")
        }
        // The one promise EVERY scenario makes: a chat is revealed where it
        // will stay. Whatever a test goes on to do, nothing may move in the
        // beat after the reveal (the composer settling its height did, by
        // 3pt, on every switch — Paul's "little hop", 2026-11-23).
        let atReveal = FeedTableCoordinator._testHops.filter { hop in
            guard let t = hop.components(separatedBy: " t=").last?.dropLast(), let s = Double(t) else { return false }
            return s < 0.5
        }
        XCTAssertEqual(atReveal, [], "the transcript moved just after it was revealed")
        retireWindow()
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

    // A wall of text: a long reply, a pasted paragraph — a row far taller
    // than its neighbours.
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

    let link = URL(string: "https://example.invalid/story")!

    // One of everything a row can draw (TableParityTests checks each fits).
    func kitchenSink(base: Int64 = 1_000) -> [ChatFeedModel.Message] {
        var rows: [ChatFeedModel.Message] = []
        func add(_ text: String, mine: Bool = false, _ edit: (inout ChatFeedModel.Message) -> Void = { _ in }) {
            var m = message(base + Int64(rows.count), text, mine: mine)
            edit(&m)
            rows.append(m)
        }
        add("A plain message")
        add("Your own message", mine: true)
        add(wall(lines: 6))
        add(wall(lines: 6), mine: true)
        add("A reply") { $0.reply = ReplyRef(id: base, name: "Bo", snippet: "A plain message") }
        add("With reactions") {
            $0.reactions = [Reaction(emoji: "👍", count: 2, mine: true), Reaction(emoji: "🎉", count: 1, mine: false)]
        }
        add("```\nlet code = true\nlet more = code\n```")
        add("- one\n- two\n\n> and a quote\n\n**bold** and `code` and *italic*")
        add("See \(link.absoluteString) for the story")
        add("A photo") {
            $0.attachments = [Attachment(id: "img", name: "a.jpg", type: "image/jpeg", w: 1200, h: 800)]
        }
        add("") { $0.attachments = [Attachment(id: "img2", name: "b.jpg", type: "image/jpeg", w: 800, h: 1200)] }
        add("A clip") {
            $0.attachments = [Attachment(id: "vid", name: "c.mp4", type: "video/mp4", w: 1280, h: 720, dur: 12)]
        }
        add("A file") { $0.attachments = [Attachment(id: "doc", name: "d.pdf", type: "application/pdf", size: 12_345)] }
        add("waves") { $0.action = true }
        add("Has a thread") { $0.replyCount = 2 }
        add("Edited") { $0.edited = true }
        // A day later: a separator above it.
        var later = message(base + Int64(rows.count), "The next day")
        later.at += 90_000
        rows.append(later)
        add("After the separator") { $0.at = later.at + 60 }
        return rows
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

    // Mounts the feed and pumps until it has revealed itself — the offset
    // resting at the content's end.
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
    // view's visible height. A test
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
    // edge: the document's end less the clip height, plus the bottom content
    // inset that keeps the newest row clear of the composer band.
    func endOffset(_ sv: NSScrollView) -> CGFloat {
        (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + sv.contentInsets.bottom
    }

    // The reader scrolling back — a programmatic scroll of the clip view, the
    // way AppKit itself moves it: a POSITION, not a live gesture (no NSEvent),
    // so the feed sees a reader who scrolled up a while ago and has settled.
    func scrollUp(_ sv: NSScrollView, by dy: CGFloat) {
        var origin = sv.contentView.bounds.origin
        origin.y -= dy
        sv.contentView.scroll(to: origin)
        sv.reflectScrolledClipView(sv.contentView)
    }
}
