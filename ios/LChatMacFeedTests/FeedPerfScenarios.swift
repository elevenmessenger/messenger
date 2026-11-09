import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The measurement matrix behind `./tools/dev perf mac`: every trigger
// (FeedPerfHarness) × theme (classic, gather) × layout (the render window,
// and all rows — the feed before #1573) × loaded rows (200, 1,000), plus the
// window-level chrome on/off over an all-rows feed. Each reading prints one
// `PERF {json}` line; perf mac collects them into a table, a local history
// file and a delta against this machine's previous run.
//
// Measurements, not gates — a few minutes of long feeds mounted back to
// back, so they skip unless asked for (TEST_RUNNER_PERF=1; perf mac sets it
// and runs this class alone, in its own xcodebuild). The gates that DO run
// in the default suite are FeedPerfGateTests.
@MainActor
final class FeedPerfScenarios: FeedPerfTestCase {

    private func requested() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PERF"] == "1",
                          "FeedPerfScenarios run with ./tools/dev perf mac (TEST_RUNNER_PERF=1)")
    }

    private func matrix(theme: String, layout: String) {
        setTheme(theme)
        setLayout(layout)
        for rows in [200, 1000] {
            let f = mountStage(rows: rows)
            report("switch", theme: theme, layout: layout, rows: rows, switchThread(f))
            report("arrival", theme: theme, layout: layout, rows: rows, arrival(f))
            report("arrival-live", theme: theme, layout: layout, rows: rows, arrivalLive(f))
            report("keystroke", theme: theme, layout: layout, rows: rows, keystroke(f))
            report("presence", theme: theme, layout: layout, rows: rows, presencePublish(f))
            report("app-publish", theme: theme, layout: layout, rows: rows, unrelatedAppPublish(f))
            report("text-size", theme: theme, layout: layout, rows: rows, textSizeChange(f))
            report("scroll-back", theme: theme, layout: layout, rows: rows, scrollBack(f))
            report("first-open", theme: theme, layout: layout, rows: rows, firstOpen(rows: rows))
            retireWindow()
        }
    }

    func testClassicWindow() throws { try requested(); matrix(theme: "classic", layout: "window") }
    func testGatherWindow() throws { try requested(); matrix(theme: "gather", layout: "window") }
    func testClassicAllRows() throws { try requested(); matrix(theme: "classic", layout: "all") }
    func testGatherAllRows() throws { try requested(); matrix(theme: "gather", layout: "all") }
    func testClassicTable() throws { try requested(); matrix(theme: "classic", layout: "table") }

    // The same feed WITHOUT RootView's window-level modifiers, every row laid
    // out: set against testClassicAllRows' readings (chrome on, otherwise
    // identical), the difference is what the window level costs — where a
    // window-wide preference walk would show (see
    // FeedPerfGateTests.testWindowLevelModifiersDoNotWalkTheFeed). Bare only,
    // so no reading here shares a key with the matrix's.
    func testWindowChrome() throws {
        try requested()
        setTheme("classic")
        setLayout("all")
        for rows in [200, 1000] {
            let f = mountStage(rows: rows, chrome: false)
            report("keystroke", theme: "classic", layout: "all", rows: rows, chrome: false, keystroke(f))
            report("arrival", theme: "classic", layout: "all", rows: rows, chrome: false, arrival(f))
            report("switch", theme: "classic", layout: "all", rows: rows, chrome: false, switchThread(f))
            retireWindow()
        }
    }
}
