import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The REAL NativeFeedView over its table container: the arrival/pin
// scenarios ArrivalPinTests and RevealedFeedTests guard, plus the counts the
// table makes possible. Harness: MacFeedHarness; table contract on its own:
// FeedTableTests.
@MainActor
final class TableFeedTests: MacFeedTestCase {

    override func setUp() {
        super.setUp()
        FeedTableCoordinator._testForgetHeights()
    }

    // ---- a chat switch should be invisible (Paul, 2026-11-05: "every time I
    // click between chats, the scrollbar becomes visible for a second and the
    // messages kind of jump" — Messages switches without either) ----------

    // Mounts without the harness's settle pump, recording the transcript
    // every 10ms from the first moment it has rows.
    private func mountWatching(_ model: ChatFeedModel, _ thread: ChatThread,
                               for seconds: TimeInterval = 1.5)
        -> (sv: NSScrollView?, frames: [(docH: CGFloat, offset: CGFloat)]) {
        let app = MacAppState()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [],
                                  instance: nil, app: app, mentionAvatar: { _ in nil })
            .environmentObject(app)
        let host = NSHostingView(rootView: FeedHost(knobs: knobs, feed: AnyView(feed)))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 520, height: 640),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        var frames: [(CGFloat, CGFloat)] = []
        var sv: NSScrollView?
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            sv = sv ?? Self.feedScrollView(in: host)
            // From the moment the container would REVEAL it (isSettled):
            // anything that moves after that, the reader sees.
            if let sv = sv as? FeedScrollView, sv._testIsSettled,
               let t = sv.documentView as? NSTableView, t.numberOfRows > 0 {
                frames.append((t.frame.height, sv.contentView.bounds.origin.y))
            }
        }
        return (sv, frames)
    }

    // Once the transcript is revealed, nothing about it moves: its rows are
    // already at their real width (no re-wrap a beat later) and it's already
    // at the newest message (no scroll a beat later). Wrapping text, so a
    // wrong first width would show as a different document height.
    func testOpeningNeverMovesOnceRevealed() {
        let rows = history().enumerated().map { i, m in
            i % 5 == 0 ? message(m.id, wall(lines: 3), mine: m.mine) : m
        }
        let (model, thread) = makeModel(rows)
        let (_, frames) = mountWatching(model, thread)
        guard let first = frames.first, let last = frames.last else { return XCTFail("never drew rows") }
        XCTAssertEqual(first.docH, last.docH, accuracy: 0.5,
                       "the rows re-wrapped after they were drawn (\(first.docH) → \(last.docH))")
        XCTAssertEqual(first.offset, last.offset, accuracy: 0.5,
                       "the transcript scrolled after it was drawn (\(first.offset) → \(last.offset))")
    }

    // No scroller while the open scrolls the hidden table to the newest row
    // (an overlay scroller shown by that scroll would linger into the
    // reveal), and none flashed; it's there once the table is revealed.
    func testOpeningNeverShowsTheScrollbar() {
        FeedScrollView._testFlashes = 0
        let (model, thread) = makeModel(history())
        let (sv, _) = mountWatching(model, thread)
        XCTAssertEqual(FeedScrollView._testFlashes, 0, "AppKit flashed the scroller on open")
        if NSScroller.preferredScrollerStyle == .overlay {
            XCTAssertTrue(sv?.hasVerticalScroller == true, "the scroller arrives with the reveal")
        }
    }

    // The newest bubble keeps its breathing room above the composer
    // ("the bottom message was slightly obscured by the composer").
    func testTheNewestRowClearsTheComposer() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        let last = table.rect(ofRow: table.numberOfRows - 1)
        // The composer overlaps the table's bottom (messages scroll beneath
        // it); the insets are its height plus the breathing room.
        let composerTop = sv.contentView.bounds.maxY - sv.contentInsets.bottom + 6
        XCTAssertGreaterThan(sv.contentInsets.bottom, 30, "the composer's height reaches the table")
        XCTAssertGreaterThanOrEqual(composerTop - last.maxY, 6,
                                    "the newest row sits \(composerTop - last.maxY)pt above the composer")
        XCTAssertLessThanOrEqual(composerTop - last.maxY, 12)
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

    // ---- scroll memory: a chat you left scrolled back reopens there --------

    private func space() -> SavedInstance {
        SavedInstance(origin: "https://example.invalid", deviceToken: "tok",
                      screenName: "Paul", userPub: "", userPriv: "")
    }

    func testAChatLeftScrolledBackReopensWhereYouWere() {
        let (model, thread) = makeModel(history())
        let app = MacAppState(), inst = space()
        var sv = mount(model, thread, app: app, instance: inst)
        scrollUp(sv, by: 1200)
        pump(0.2)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        let row = table.row(at: NSPoint(x: 1, y: sv.contentView.bounds.minY + 1))
        let y = table.rect(ofRow: row).minY - sv.contentView.bounds.minY

        retireWindow()
        pump(0.2)
        XCTAssertNotNil(app.feedScrollAnchors[inst.id + "|" + thread.id], "leaving saved the position")

        sv = mount(model, thread, app: app, instance: inst)
        guard let again = sv.documentView as? NSTableView else { return XCTFail("no table") }
        XCTAssertEqual(again.rect(ofRow: row).minY - sv.contentView.bounds.minY, y, accuracy: 1,
                       "the same row, at the same place")
        XCTAssertGreaterThan(endOffset(sv) - offset(sv), 500, "not at the bottom")

        // And it's a reading position, not a pin: arrivals don't move it.
        let before = offset(sv)
        model._testFoldLive(message(999, "Arrived while you were reading"))
        pump(0.2)
        XCTAssertEqual(offset(sv), before, accuracy: 1)
    }

    func testAChatLeftAtTheBottomReopensAtTheBottom() {
        let (model, thread) = makeModel(history())
        let app = MacAppState(), inst = space()
        _ = mount(model, thread, app: app, instance: inst)
        retireWindow()
        pump(0.2)
        XCTAssertNil(app.feedScrollAnchors[inst.id + "|" + thread.id], "at the bottom saves nothing")

        model._testFoldLive(message(999, "Arrived while you were away"))
        let sv = mount(model, thread, app: app, instance: inst)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2, "the newest message, including what arrived")
    }

    // ---- gather's row hover, driven by the table's one tracking area -------

    private func withGather(_ body: () -> Void) {
        let saved = UserDefaults.standard.object(forKey: "nativeTheme")
        UserDefaults.standard.set("gather", forKey: "nativeTheme")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "nativeTheme") }
            else { UserDefaults.standard.removeObject(forKey: "nativeTheme") }
        }
        body()
    }

    // The window point at the middle of a table row.
    private func point(ofRow row: Int, _ sv: NSScrollView) -> NSPoint {
        let t = sv.documentView as! NSTableView
        let r = t.rect(ofRow: row)
        return t.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
    }

    // Moving between rows re-runs the hover chrome of the row left and the row
    // entered — nothing else, and nothing is re-measured (hover is overlay
    // chrome: it must never resize a row or move the transcript).
    func testHoverMovesBetweenRowsWithoutRelayout() {
        withGather {
            let (model, thread) = makeModel(history())
            guard let sv = mount(model, thread) as? FeedScrollView,
                  let t = sv.documentView as? NSTableView else { return XCTFail("no table") }
            let a = t.numberOfRows - 3, b = t.numberOfRows - 4
            let before = offset(sv)
            FeedTableCoordinator._testRowsMeasured = 0

            MessageRowHover._testBodyRuns = 0
            sv._testHover(at: point(ofRow: a, sv))
            pump(0.1)
            XCTAssertGreaterThanOrEqual(MessageRowHover._testBodyRuns, 1, "the entered row draws its hover")
            XCTAssertLessThanOrEqual(MessageRowHover._testBodyRuns, 2)

            MessageRowHover._testBodyRuns = 0
            sv._testHover(at: point(ofRow: b, sv))
            pump(0.1)
            XCTAssertGreaterThanOrEqual(MessageRowHover._testBodyRuns, 2, "left and entered")
            XCTAssertLessThanOrEqual(MessageRowHover._testBodyRuns, 4)

            MessageRowHover._testBodyRuns = 0
            sv._testHover(at: nil)
            pump(0.1)
            XCTAssertGreaterThanOrEqual(MessageRowHover._testBodyRuns, 1, "leaving clears it")

            XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0, "hover re-measured a row")
            XCTAssertEqual(offset(sv), before, accuracy: 0.5, "hover moved the transcript")
        }
    }

    // Content scrolling under a still pointer moves the hover to the row now
    // under it — no mouse event fires for that.
    func testScrollUnderAStillPointerMovesTheHover() {
        withGather {
            let (model, thread) = makeModel(history())
            guard let sv = mount(model, thread) as? FeedScrollView else { return XCTFail("no table") }
            let p = point(ofRow: (sv.documentView as! NSTableView).numberOfRows - 3, sv)
            sv._testHover(at: p)
            pump(0.1)
            MessageRowHover._testBodyRuns = 0
            scrollUp(sv, by: 300)
            pump(0.1)
            XCTAssertGreaterThanOrEqual(MessageRowHover._testBodyRuns, 2, "the hover followed the scroll")
            sv._testHover(at: nil)
        }
    }

    // ---- the times gutter: a slide, not a re-wrap ---------------------------

    private func pixels(_ view: NSView) -> Data? {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])
    }

    // Showing the times redraws the rows (yours slide, the times appear) but
    // measures nothing and moves nothing — the swipe it replaced narrowed every
    // bubble, re-laying every row on every frame.
    func testShowingTimesSlidesRowsWithoutRelayout() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let docH = sv.documentView?.frame.height ?? 0
        let before = offset(sv)
        let shut = pixels(sv)
        FeedTableCoordinator._testRowsMeasured = 0
        FeedTableRows._testKeysBuilt = 0
        defer { FeedTimes.shared.shown = false }

        FeedTimes.shared.shown = true
        pump(0.2)
        XCTAssertNotEqual(pixels(sv), shut, "the rows slid and the times appeared")
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0, "a row was re-measured")
        XCTAssertEqual(FeedTableRows._testKeysBuilt, 0, "row keys were rebuilt")
        XCTAssertEqual(sv.documentView?.frame.height ?? 0, docH, accuracy: 0.5)
        XCTAssertEqual(offset(sv), before, accuracy: 0.5)

        FeedTimes.shared.shown = false
        pump(0.2)
        XCTAssertEqual(pixels(sv), shut, "hidden again, exactly as before")
    }

    // It's a setting, not a peek: a chat opened while it's on shows them.
    func testShowTimesSurvivesSwitchingChats() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let hidden = pixels(sv)
        retireWindow()
        defer { FeedTimes.shared.shown = false }
        FeedTimes.shared.shown = true
        let (again, otherThread) = makeModel(history())
        let reopened = mount(again, otherThread)
        XCTAssertNotEqual(pixels(reopened), hidden)
    }

    // The menu's item follows the setting when it opens, not when the row was
    // built — a table row isn't rebuilt as times toggle.
    func testTheMenuItemReadsTheLiveState() {
        var actions = MessageActions(onReply: {}, onReplyInThread: {}, onReact: { _ in })
        actions.onToggleTimes = {}
        var shown = false
        actions.timesShownLive = { shown }
        func titles() -> [String] {
            MessageRightClick.buildMenu(actions: actions, mine: false, timestamp: "").items.map(\.title)
        }
        XCTAssertTrue(titles().contains("Show Times"))
        shown = true
        XCTAssertTrue(titles().contains("Hide Times"))
    }

    // ---- the typing bubble: a permanent last row --------------------------

    private func lastRowHeight(_ sv: NSScrollView) -> CGFloat {
        guard let t = sv.documentView as? NSTableView, t.numberOfRows > 0 else { return 0 }
        return t.rect(ofRow: t.numberOfRows - 1).height
    }

    // Someone starts typing while you're at the bottom: the bubble shows, in
    // view, and the table's rows are the same rows (no structural change).
    func testTypingShowsTheBubbleInViewWithoutRestructuring() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        let rows = table.numberOfRows
        XCTAssertLessThanOrEqual(lastRowHeight(sv), 1, "nobody typing: the typing row is empty")

        model._testInject(typing: ["Bo"])
        pump(0.2)
        XCTAssertEqual(table.numberOfRows, rows, "typing never inserts or removes a row")
        XCTAssertGreaterThan(lastRowHeight(sv), 20, "the bubble is drawn")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2, "and in view")

        model._testInject(typing: [])
        pump(0.2)
        XCTAssertEqual(table.numberOfRows, rows)
        XCTAssertLessThanOrEqual(lastRowHeight(sv), 1)
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // A message arriving while someone types lands ABOVE the typing row,
    // still one key built and one row measured.
    func testArrivalWhileSomeoneTypesLandsAboveTheBubble() {
        let (model, thread) = makeModel(history())
        model._testInject(typing: ["Bo"])
        let sv = mount(model, thread)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        FeedTableRows._testKeysBuilt = 0
        FeedTableCoordinator._testRowsMeasured = 0

        model._testFoldLive(message(999, "Arrived mid-typing"))
        pump(0.2)

        XCTAssertEqual(FeedTableRows._testKeysBuilt, 1)
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 1, "the new row only — the typing row is unchanged")
        XCTAssertGreaterThan(lastRowHeight(sv), 20, "the bubble is still the last row")
        XCTAssertGreaterThan(table.rect(ofRow: table.numberOfRows - 2).height, 20, "the arrival sits above it")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // Typing never moves a reader who has scrolled back.
    func testTypingLeavesAReaderInHistoryAlone() {
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        scrollUp(sv, by: 1200)
        pump(0.2)
        let before = offset(sv)
        model._testInject(typing: ["Bo"])
        pump(0.2)
        XCTAssertEqual(offset(sv), before, accuracy: 1)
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


// 🤖 A chat SWITCH the way NativeChatView does one: both feeds in a ZStack
// keyed by thread, the outgoing one held on top until the incoming one
// settles (or 0.4s), and the frosted header riding over the feed as a top
// safe-area inset. Records the incoming transcript from the moment the
// outgoing cover drops — what the reader actually sees.
@MainActor
final class TableSwitchTests: MacFeedTestCase {
    final class Switcher: ObservableObject {
        @Published var current = 0
        @Published var outgoing: Int?
        var gen = 0
    }

    private struct SwitchHost: View {
        @ObservedObject var s: Switcher
        @EnvironmentObject var app: MacAppState
        let feeds: [(ChatFeedModel, ChatThread)]
        private var mounted: [Int] {
            var ids = [s.current]
            if let o = s.outgoing, o != s.current { ids.append(o) }
            return ids
        }
        private func feedView(_ i: Int) -> some View {
            let s = self.s
            let (model, thread) = feeds[i]
            return NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [], app: app,
                                  mentionAvatar: { _ in nil },
                                  onSettled: { if i == s.current { s.outgoing = nil } })
                .id(thread.id)
                .zIndex(i == s.outgoing ? 1 : 0)
        }
        var body: some View {
            ZStack {
                ForEach(mounted, id: \.self) { i in feedView(i) }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.gray.opacity(0.2).frame(height: 52) // the frosted header
            }
        }
    }

    override func setUp() {
        super.setUp()
        FeedTableCoordinator._testForgetHeights()
    }

    private func feed(_ id: String, base: Int64) -> (ChatFeedModel, ChatThread) {
        var rows: [ChatFeedModel.Message] = []
        for i in 0..<60 {
            let text: String = i % 5 == 0 ? wall(lines: 3) : "Message \(i) in \(id)"
            let msgID: Int64 = base + Int64(i)
            rows.append(message(msgID, text, mine: i % 3 == 0))
        }
        let (model, _) = makeModel(rows)
        let thread = ChatThread(id: id, kind: "dm", title: id, preview: "", lastAt: 0, unread: false,
                                pinned: false, hidden: false, members: [], threadKeyB64: "")
        return (model, thread)
    }

    func testSwitchingShowsNoMotionAfterTheCoverDrops() {
        let s = Switcher()
        let feeds = [feed("A", base: 10_000), feed("B", base: 50_000)]
        let app = MacAppState()
        let host = NSHostingView(rootView: SwitchHost(s: s, feeds: feeds).environmentObject(app))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 600, height: 700),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(1.5)

        FeedScrollView._testFlashes = 0
        for round in 0..<4 {
            s.outgoing = s.current
            s.current ^= 1
            s.gen += 1
            let gen = s.gen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if s.gen == gen { s.outgoing = nil } }
            var seen: [(docH: CGFloat, offset: CGFloat, insetTop: CGFloat, clipH: CGFloat)] = []
            let until = Date().addingTimeInterval(1.2)
            while Date() < until {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
                // Visible = the cover has dropped: only the incoming feed is mounted.
                guard s.outgoing == nil else { continue }
                // The transcript: the one tall scroll view left (the
                // composer's views are short).
                var tall: [NSScrollView] = []
                func walk(_ v: NSView) {
                    if let sv = v as? NSScrollView, sv.frame.height > 300 { tall.append(sv) }
                    v.subviews.forEach(walk)
                }
                walk(host)
                guard tall.count == 1, let sv = tall.first, let doc = sv.documentView,
                      doc.frame.height > sv.contentView.bounds.height else { continue }
                seen.append((doc.frame.height, sv.contentView.bounds.origin.y,
                             sv.contentInsets.top, sv.contentView.bounds.height))
            }
            guard let first = seen.first, let last = seen.last else {
                XCTFail("round \(round): the incoming feed never showed alone"); continue
            }
            XCTAssertGreaterThanOrEqual(first.insetTop, 52, "round \(round): messages scroll beneath the header")
            XCTAssertEqual(first.docH, last.docH, accuracy: 0.5, "round \(round): rows re-laid after reveal")
            XCTAssertEqual(first.clipH, last.clipH, accuracy: 0.5, "round \(round): the viewport changed after reveal")
            XCTAssertEqual(first.offset, last.offset, accuracy: 0.5,
                           "round \(round): the transcript moved after reveal (\(first.offset) → \(last.offset)); insetTop \(first.insetTop) → \(last.insetTop)")
        }
        XCTAssertEqual(FeedScrollView._testFlashes, 0)
    }

    // 🤖 The same switch over chats that end in one of everything — a cached
    // link card, photos, a clip, a file — judged on EVERY frame after the
    // cover drops, not just the first against the last: "a small scroll up,
    // then down" (Paul, 2026-11-23) ends where it began, and passed the gate
    // above. Nothing about a revealed chat may move, even for a frame.
    func testSwitchingRichChatsNeverMovesAFrame() {
        let s = Switcher()
        var feeds: [(ChatFeedModel, ChatThread)] = []
        for (id, base) in [("A", Int64(10_000)), ("B", Int64(50_000))] {
            let rows = history().map { message(base + $0.id, $0.text, mine: $0.mine) } + kitchenSink(base: base + 2_000)
            let (model, _) = makeModel(rows)
            model._testUnfurlFetch = { url in
                LinkPreview(url: url, title: "A story worth reading",
                            description: "Three paragraphs of standfirst that wrap under the title.",
                            imageURL: URL(string: "https://example.invalid/story.jpg"))
            }
            let done = expectation(description: "card cached")
            let url = link
            Task { @MainActor in _ = await model.unfurl(url); done.fulfill() }
            wait(for: [done], timeout: 5)
            feeds.append((model, ChatThread(id: id, kind: "dm", title: id, preview: "", lastAt: 0, unread: false,
                                            pinned: false, hidden: false, members: [], threadKeyB64: "")))
        }
        let app = MacAppState()
        let host = NSHostingView(rootView: SwitchHost(s: s, feeds: feeds).environmentObject(app))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 600, height: 700),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(1.5)

        FeedTableCoordinator._testHops = []
        for round in 0..<6 {
            s.outgoing = s.current
            s.current ^= 1
            s.gen += 1
            let gen = s.gen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if s.gen == gen { s.outgoing = nil } }
            var seen: [(docH: CGFloat, offset: CGFloat, end: CGFloat)] = []
            let until = Date().addingTimeInterval(1.5)
            while Date() < until {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
                guard s.outgoing == nil else { continue }
                var tall: [NSScrollView] = []
                func walk(_ v: NSView) {
                    if let sv = v as? NSScrollView, sv.frame.height > 300 { tall.append(sv) }
                    v.subviews.forEach(walk)
                }
                walk(host)
                guard tall.count == 1, let sv = tall.first, let doc = sv.documentView,
                      doc.frame.height > sv.contentView.bounds.height else { continue }
                seen.append((doc.frame.height, sv.contentView.bounds.origin.y, endOffset(sv)))
            }
            guard let first = seen.first else { XCTFail("round \(round): the incoming feed never showed alone"); continue }
            let offsets = seen.map(\.offset), heights = seen.map(\.docH)
            let trace = seen.reduce(into: [String]()) { out, f in
                let s = "\(Int(f.offset))/\(Int(f.docH))"
                if out.last != s { out.append(s) }
            }.prefix(10).joined(separator: " ")
            XCTAssertEqual(offsets.min()!, offsets.max()!, accuracy: 0.5,
                           "round \(round): the transcript moved after reveal — offset/height \(trace)")
            XCTAssertEqual(heights.min()!, heights.max()!, accuracy: 0.5,
                           "round \(round): rows changed height after reveal — offset/height \(trace)")
            XCTAssertEqual(first.offset, first.end, accuracy: 2, "round \(round): revealed off the newest message")
        }
        XCTAssertEqual(FeedTableCoordinator._testHops, [], "the table's own hop recorder saw the transcript move")
    }
}
