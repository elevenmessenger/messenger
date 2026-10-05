import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 Performance GATES for the Mac feed, in the default suite
// (`./tools/dev test macfeed`). None of them reads a clock: each asserts a
// COUNT of what a trigger made the feed do — rows built, feed passes,
// window-level preference combines — via the app's DEBUG counters
// (FeedPerfHarness). So a red gate means the work changed shape, never that
// the machine was busy. CPU time is measured by `./tools/dev perf mac` and
// read by people (docs/performance.md); it is too noisy to gate here.
//
// What they guarantee, against the shipping layout (the 60-row render
// window, classic theme, RootView's window-level modifiers applied):
// - a thread switch or first open builds about one window of rows, whatever
//   the loaded history (and the same number at 1,000 rows as at 200);
// - an arrival builds the new row, not the feed; a Text Size change
//   rebuilds no rows; scrolling back widens by one window, not to the top;
// - a keystroke, a presence/sidebar publish or an unrelated MacAppState
//   publish builds no rows and doesn't re-run the feed's row list;
// - the LAYOUT work of a switch, an arrival and a Text Size change is the
//   same at 1,000 loaded rows as at 200 (the scaling gate);
// - RootView's window-level modifiers combine no preference across the feed;
// - under gather, the row hover is ONE AppKit tracking view per feed, and a
//   hover move re-runs two rows' hover chrome — no feed row, no feed pass.
//
// Each gate's comment records how it was shown to FAIL: a gate nobody has
// seen go red is a comment, not a test.
@MainActor
final class FeedPerfGateTests: FeedPerfTestCase {

    private let windowRows = 60

    override func setUp() {
        super.setUp()
        setTheme("classic")
        setLayout("window")
    }

    // Seen red (2026-10-04): the render window off (_testWindowRows =
    // Int.max) — a switch built 400 rows at 200 loaded and 2,000 at 1,000
    // (every row, twice; see rowsPerSwitch): ×5 with history. FeedRow.==
    // forced false — 300 at both sizes.
    func testSwitchBuildsOnlyTheRenderWindow() {
        var built: [Int: Int] = [:]
        for rows in [200, 1000] {
            let f = mountStage(rows: rows)
            let r = switchThread(f)
            built[rows] = r.rowBodies
            XCTAssertLessThanOrEqual(r.rowBodies, Self.rowsPerSwitch * windowRows,
                                     "a switch at \(rows) rows built \(r.rowBodies) rows — more than the window")
            retireWindow()
        }
        XCTAssertEqual(built[1000] ?? 0, built[200] ?? -1,
                       "rows built per switch grew with loaded history (\(built[200] ?? 0) at 200 → \(built[1000] ?? 0) at 1,000)")
    }

    // Seen red: the render window off — a 1,000-row first open built 2,000
    // rows; FeedRow.== forced false — 300.
    func testFirstOpenBuildsOnlyTheRenderWindow() {
        let r = firstOpen(rows: 1000)
        XCTAssertLessThanOrEqual(r.rowBodies, Self.rowsPerSwitch * windowRows,
                                 "a first open of a 1,000-row chat built \(r.rowBodies) rows")
    }

    // Seen red: FeedRow.== forced false — one arrival built 64 rows (the
    // window, plus rebuilds in the pin's settle passes).
    func testArrivalBuildsOnlyTheNewRow() {
        let f = mountStage(rows: 1000)
        let r = arrival(f)
        XCTAssertLessThanOrEqual(r.rowBodies, 2, "one arrival built \(r.rowBodies) rows")
    }

    // Seen red: the draft read in the row list's pass (`let _ = draft` in
    // feedRows) — each keystroke re-ran the row list once. FeedRow's
    // Equatable then skipped every row (0 built), which is why passes are
    // gated as well as rows.
    func testKeystrokeBuildsNoRows() {
        let f = mountStage(rows: 1000)
        let r = keystroke(f)
        XCTAssertEqual(r.rowBodies, 0, "a keystroke built \(r.rowBodies) feed rows")
        XCTAssertEqual(r.feedPasses, 0, "a keystroke re-ran the feed's row list \(r.feedPasses)×")
    }

    // Seen red: NativeFeedView.== forced false — each presence beat re-ran
    // the feed's row list (1 pass per beat).
    func testPresencePublishSkipsTheFeed() {
        let f = mountStage(rows: 1000)
        let r = presencePublish(f)
        XCTAssertEqual(r.feedPasses, 0, "a presence/sidebar publish re-ran the feed \(r.feedPasses)×")
        XCTAssertEqual(r.rowBodies, 0)
    }

    // Seen red: NativeFeedView.== forced false (the container re-inits the
    // feed on every MacAppState publish; == is what skips it) — 1 pass each.
    func testUnrelatedAppPublishSkipsTheFeed() {
        let f = mountStage(rows: 1000)
        let r = unrelatedAppPublish(f)
        XCTAssertEqual(r.feedPasses, 0, "an unrelated MacAppState publish re-ran the feed \(r.feedPasses)×")
        XCTAssertEqual(r.rowBodies, 0)
    }

    // Seen red: FeedRow.== forced false — the change rebuilt all 60 rows.
    func testTextSizeChangeRebuildsNoRows() {
        let f = mountStage(rows: 1000)
        let r = textSizeChange(f)
        XCTAssertEqual(r.rowBodies, 0, "a Text Size change rebuilt \(r.rowBodies) row bodies (the size reaches rows through the environment)")
    }

    // Seen red: widenWindow lowering the floor all the way (next = 0) —
    // one scroll-back built the other 940 loaded rows. FeedRow.== forced
    // false — 180. The render window off — it never widens (0, also red).
    func testScrollBackWidensByOneWindow() {
        let f = mountStage(rows: 1000)
        let r = scrollBack(f)
        XCTAssertGreaterThan(r.rowBodies, 0, "scrolling back to the window's top never widened it")
        XCTAssertLessThanOrEqual(r.rowBodies, windowRows,
                                 "one scroll-back widen built \(r.rowBodies) rows — more than a window's worth")
    }

    // The scaling gate: the LAYOUT work a trigger costs (row geometry probes —
    // one per laid-out row per layout pass) at 1,000 loaded rows against 200.
    // Today it is identical: switch 360/360, arrival 126/126, Text Size
    // 64/64. Seen red: the render window off — switch 1,224 → 6,024, arrival
    // 406 → 2,006, Text Size 204 → 1,004 (×5, the history's own ratio).
    // A keystroke and presence/app publishes run no row probes at all (0 at
    // both sizes, window or not), so they're gated above on not re-running
    // the row list; their CPU 1,000÷200 ratio is report-only (perf mac).
    func testLayoutWorkDoesNotScaleWithHistory() {
        var probes: [String: [Int: Int]] = [:]
        for rows in [200, 1000] {
            let f = mountStage(rows: rows)
            probes["arrival", default: [:]][rows] = arrival(f).probes
            probes["text-size", default: [:]][rows] = textSizeChange(f).probes
            probes["switch", default: [:]][rows] = switchThread(f).probes
            retireWindow()
        }
        for (trigger, at) in probes {
            let small = at[200] ?? 0, large = at[1000] ?? 0
            XCTAssertGreaterThan(small, 0, "\(trigger) laid out no rows at all — is the probe counter wired?")
            XCTAssertLessThanOrEqual(large, 2 * small,
                                     "\(trigger): layout work grew with loaded history (\(small) probes at 200 rows → \(large) at 1,000)")
        }
    }

    // RootView's window-level modifiers (RootWindowChrome + DetailDropNet,
    // the SAME modifiers RootView applies) over a long feed: an arrival and a
    // switch must not combine the window's preference keys across the rows.
    // Seen red: the rail tooltip read put back at the window root the way it
    // was before #1572 (overlayPreferenceValue(RailTooltipKey.self) in
    // RootWindowChrome) — 128 combines per arrival and 196 per switch over
    // the 60-row window (~2 per laid-out row; 2,008 per arrival with all
    // 1,000 rows laid out), against 0 today. The drop net's half of #1572
    // (onDrop on the container) combines a private SwiftUI preference no
    // counter can reach, and its CPU cost here was inside the noise; it is
    // covered by the rule on DetailDropNet and by `perf sample`'s
    // preference-combiner listing (docs/performance.md).
    func testWindowLevelModifiersDoNotWalkTheFeed() {
        let f = mountStage(rows: 1000, chrome: true)
        for (name, r) in [("arrival", arrival(f)), ("switch", switchThread(f))] {
            XCTAssertLessThanOrEqual(r.tooltipReduces, 4,
                                     "\(name): RailTooltipKey combined \(r.tooltipReduces)× — read above the feed?")
            XCTAssertLessThanOrEqual(r.profileReduces, 4,
                                     "\(name): RailProfileAvatarKey combined \(r.profileReduces)× — read above the feed?")
        }
    }

    // ---- gather's row hover ----------------------------------------------

    // 🤖 One AppKit tracking view for the whole transcript, whatever the
    // rows — SwiftUI syncs every representable on every layout commit, which
    // is what made gather ~2× classic on every trigger. Seen red (2026-10-04):
    // a per-row MessageHoverTracker.TrackingView put back inside
    // MessageRowHover — 61 views at 200 rows and at 1,000 (the render
    // window's 60 rows plus the feed's one).
    func testGatherFeedTracksHoverWithOneView() throws {
        setTheme("gather")
        for rows in [200, 1000] {
            let f = mountStage(rows: rows)
            let views = MessageHoverTests.trackingViews(in: f.host)
            XCTAssertEqual(views.count, 1, "\(views.count) hover tracking views over a \(rows)-row gather feed")
            let view = try XCTUnwrap(views.first)
            XCTAssertTrue(view.observesScrolling,
                          "the tracker isn't inside the feed's scroll view — a scroll under a still pointer would never re-hit-test")
            XCTAssertGreaterThan(view.tracker?.rows.count ?? 0, windowRows / 2,
                                 "the window's rows aren't reporting their rects to the tracker")
            retireWindow()
        }
    }

    // Moving the pointer between rows re-runs the two rows' hover chrome
    // (the row left, the row entered) — never the feed, never a FeedRow.
    // Seen red (2026-10-04): MessageRowHover observing ONE shared
    // @Published hovered id (every row's chrome reading `tracker.hovered`
    // through an @EnvironmentObject) — 60 chrome bodies per move, every row
    // in the window. (FeedRow bodies and feed passes stayed 0 either way.)
    func testHoverMoveRerunsOnlyTheTwoRows() throws {
        setTheme("gather")
        let f = mountStage(rows: 1000)
        let view = try XCTUnwrap(MessageHoverTests.trackingViews(in: f.host).first)
        let tracker = try XCTUnwrap(view.tracker)
        let ids = tracker.rows.sorted { $0.value.minY < $1.value.minY }.map(\.key).suffix(6)
        XCTAssertEqual(ids.count, 6)
        try move(view, toRow: ids[ids.startIndex], of: tracker)
        pump(0.3)
        for id in ids.dropFirst() {
            let chrome = MessageRowHover._testBodyRuns, before = Tally.now()
            try move(view, toRow: id, of: tracker)
            pump(0.2)
            let after = Tally.now() - before
            XCTAssertEqual(tracker.hovered, id)
            XCTAssertLessThanOrEqual(MessageRowHover._testBodyRuns - chrome, 2,
                                     "one hover move re-ran \(MessageRowHover._testBodyRuns - chrome) rows' hover chrome")
            XCTAssertEqual(after.rowBodies, 0, "a hover move rebuilt \(after.rowBodies) feed rows")
            XCTAssertEqual(after.feedPasses, 0, "a hover move re-ran the feed's row list")
        }
    }

    // Content scrolling under a still pointer moves the hover to the row now
    // under it (no mouse event fires — the clip view's bounds do).
    func testScrollUnderAStillPointerMovesTheHover() throws {
        setTheme("gather")
        let f = mountStage(rows: 1000)
        let sv = try XCTUnwrap(Self.feedScrollView(in: f.host))
        let view = try XCTUnwrap(MessageHoverTests.trackingViews(in: f.host).first)
        let tracker = try XCTUnwrap(view.tracker)
        // A pointer resting mid-viewport, standing in for the real one.
        let clip = sv.contentView
        let still = clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.midY), to: nil)
        view.stillPointer = { _ in still }
        view.clipScrolled()
        let first = try XCTUnwrap(tracker.hovered, "no row under a pointer mid-viewport")
        scrollUp(sv, by: 600)
        pump(0.3)
        let now = try XCTUnwrap(tracker.hovered, "the scroll lost the hover")
        XCTAssertNotEqual(now, first, "scrolling 600pt under the pointer left the hover on the old row")
        let point = view.convert(still, from: nil)
        XCTAssertTrue(tracker.rows[now]?.contains(point) == true, "the hovered row isn't the one under the pointer")
    }

    private func move(_ view: MessageHoverTracker.TrackingView, toRow id: Int64,
                      of tracker: MessageHoverTracker) throws {
        let rect = try XCTUnwrap(tracker.rows[id])
        let window = try XCTUnwrap(view.window)
        let at = view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        view.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: at, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            clickCount: 0, pressure: 0)))
    }

    // A mount builds each laid-out row's body TWICE: the first pass lays the
    // rows out at the default stageWidth (368), then the viewport's
    // measurement changes every FeedRowKey. Measured at 120 for the 60-row
    // window; tighten to 1 if the first pass ever gets the real width.
    private static let rowsPerSwitch = 2
}
