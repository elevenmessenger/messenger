import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 Performance GATES for the Mac feed, in the default suite
// (`./tools/dev test macfeed`). None of them reads a clock: each asserts a
// COUNT of what a trigger made the feed do — rows built, rows measured, feed
// passes, window-level preference combines — via the app's DEBUG counters
// (FeedPerfHarness). So a red gate means the work changed shape, never that
// the machine was busy. CPU time is measured by `./tools/dev perf mac` and
// read by people (docs/performance.md); it is too noisy to gate here.
//
// What they guarantee, on the AppKit table (classic theme, RootView's
// window-level modifiers applied):
// - a thread switch builds about one screenful of rows and measures none it
//   has measured before, at 1,000 loaded rows as at 200;
// - an arrival builds and measures the new row, not the feed;
// - a keystroke, a presence/sidebar publish or an unrelated MacAppState
//   publish builds no rows and doesn't re-run the feed's body;
// - RootView's window-level modifiers combine no preference across the feed.
// The table's own contract (one key per live arrival, a changed row redraws
// alone, Text Size and resizing re-measure nothing, gather's one hover
// tracking area) is gated in FeedTableTests, TableFeedTests and
// TableParityTests.
//
// Each gate's comment records how it was shown to FAIL: a gate nobody has
// seen go red is a comment, not a test. (The SwiftUI stack's own gates — its
// render window, FeedRow's Equatable skip, its per-row geometry probes, the
// scaling gate read off those probes — went with it.)
@MainActor
final class FeedPerfGateTests: FeedPerfTestCase {

    // More than one 720pt window of these rows ever needs, and far fewer than
    // the 200 the smaller chat loads.
    private static let screenful = 60

    override func setUp() {
        super.setUp()
        setTheme("classic")
    }

    // Seen red (2026-11-09): FeedTableCoordinator's shared height cache
    // cleared on every mount — a switch built 200 rows and measured 201 at
    // 200 loaded, 300 and 301 at 1,000.
    func testSwitchBuildsAboutOneScreenful() {
        for rows in [200, 1000] {
            let f = mountStage(rows: rows)
            let r = switchThread(f)
            XCTAssertLessThanOrEqual(r.rowBodies, Self.screenful,
                                     "a switch at \(rows) rows built \(r.rowBodies) rows — more than a screenful")
            XCTAssertEqual(r.measured, 0, "a warm switch at \(rows) rows re-measured \(r.measured) rows")
            retireWindow()
        }
    }

    // Seen red (2026-11-09): a per-publish value (the model's feedRevision)
    // in every row's key — one arrival built 10 rows, every row on screen.
    func testArrivalBuildsOnlyTheNewRow() {
        let f = mountStage(rows: 1000)
        let r = arrival(f)
        XCTAssertLessThanOrEqual(r.rowBodies, 2, "one arrival built \(r.rowBodies) rows")
        XCTAssertLessThanOrEqual(r.measured, 2, "one arrival measured \(r.measured) rows")
    }

    // Seen red (2026-11-09): the draft read in the transcript's body
    // (`let _ = draft` in tableTranscript) — each keystroke re-ran it once.
    func testKeystrokeBuildsNoRows() {
        let f = mountStage(rows: 1000)
        let r = keystroke(f)
        XCTAssertEqual(r.rowBodies, 0, "a keystroke built \(r.rowBodies) feed rows")
        XCTAssertEqual(r.feedPasses, 0, "a keystroke re-ran the feed's body \(r.feedPasses)×")
    }

    // Seen red (2026-11-09): NativeFeedView.== forced false — each presence
    // beat re-ran the feed's body (1 pass per beat).
    func testPresencePublishSkipsTheFeed() {
        let f = mountStage(rows: 1000)
        let r = presencePublish(f)
        XCTAssertEqual(r.feedPasses, 0, "a presence/sidebar publish re-ran the feed \(r.feedPasses)×")
        XCTAssertEqual(r.rowBodies, 0)
    }

    // Seen red (2026-11-09): NativeFeedView.== forced false (the container
    // re-inits the feed on every MacAppState publish; == is what skips it) —
    // 1 pass each.
    func testUnrelatedAppPublishSkipsTheFeed() {
        let f = mountStage(rows: 1000)
        let r = unrelatedAppPublish(f)
        XCTAssertEqual(r.feedPasses, 0, "an unrelated MacAppState publish re-ran the feed \(r.feedPasses)×")
        XCTAssertEqual(r.rowBodies, 0)
    }

    // RootView's window-level modifiers (RootWindowChrome + DetailDropNet,
    // the SAME modifiers RootView applies) over a long feed: an arrival and a
    // switch must not combine the window's preference keys across the rows.
    // Seen red (on the SwiftUI stack, 2026-10-04): the rail tooltip read put
    // back at the window root the way it was before #1572
    // (overlayPreferenceValue(RailTooltipKey.self) in RootWindowChrome) — 128
    // combines per arrival and 196 per switch over a 60-row window, against 0.
    // Not re-seen red on the table, whose rows live in AppKit cells (each its
    // own hosting view) where a root read can't walk them the same way; the
    // gate stays because the feed column's own SwiftUI (composer, banners,
    // dock) still sits under it. The
    // drop net's half of #1572 combines a private SwiftUI preference no
    // counter can reach; it is covered by the rule on DetailDropNet and by
    // `perf sample`'s preference-combiner listing (docs/performance.md).
    func testWindowLevelModifiersDoNotWalkTheFeed() {
        let f = mountStage(rows: 1000, chrome: true)
        for (name, r) in [("arrival", arrival(f)), ("switch", switchThread(f))] {
            XCTAssertLessThanOrEqual(r.tooltipReduces, 4,
                                     "\(name): RailTooltipKey combined \(r.tooltipReduces)× — read above the feed?")
            XCTAssertLessThanOrEqual(r.profileReduces, 4,
                                     "\(name): RailProfileAvatarKey combined \(r.profileReduces)× — read above the feed?")
        }
    }
}
