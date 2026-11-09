import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 What a long thread costs the feed: thread switches, arrivals, Text Size
// changes and window resizes, timed against the number of LOADED rows — for
// the shipping render window, the eager VStack over every loaded row it
// replaced, and the LazyVStack the feed used before fd890a5e (see mode()),
// plus how far each moves a reader who scrolls back. `sample` of the Debug app
// switching between long chats (2026-10) put the main thread at ~98% busy,
// with the big costs — ForEach diffing every row, the scroll commit, the
// settle loop's layout passes — growing with loaded history rather than with
// what is on screen.
//
// These are measurements, not pass/fail thresholds (a CI box's clock would
// make any threshold a flake): each writes `FEEDSCALE` lines (see report),
// and asserts only that the feed still lands flush, so a layout change that
// buys speed by breaking the pin fails here.
//
// CPU is the MAIN THREAD's own CPU time (CLOCK_THREAD_CPUTIME_ID — the test
// runs on main), not wall time: the settle loops wait on asyncAfter beats
// between rounds, and wall time would mostly measure those sleeps.
@MainActor
final class FeedScaleTests: MacFeedTestCase {
    override var containerUnderTest: Bool? { false } // the stack's lazy/eager comparison

    private struct Host: View {
        @ObservedObject var knobs: Knobs
        let feed: AnyView
        var body: some View { feed.environment(\.chatFontSize, knobs.fontSize) }
    }

    override func tearDown() {
        mode("window")
        super.tearDown()
    }

    // One line per measurement, printed AND appended to a file in the host's
    // (sandboxed) temp dir — `./tools/dev test macfeed` keeps only the pass/
    // fail lines of xcodebuild's output, so a print alone never reaches you.
    private func report(_ line: String) {
        let text = "FEEDSCALE \(modeName) \(line)"
        print(text)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("feedscale.log")
        let data = Data((text + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    // A long thread that looks like a real one: mostly short lines, a wall of
    // text every 25th row (a pasted paragraph, a code block), a photo every
    // 15th (laid out from its w/h before — here, instead of — the blob loads).
    private func longHistory(_ n: Int, base: Int64) -> [ChatFeedModel.Message] {
        (0..<n).map { i in
            let id = base + Int64(i)
            if i % 25 == 24 { return message(id, wall(lines: 20), mine: i % 2 == 0) }
            var m = message(id, i % 3 == 0 ? "On my way 👍"
                            : "Message \(i) — a bit of ordinary chat that wraps once or so in the bubble",
                            mine: i % 3 == 0)
            if i % 15 == 14 {
                m.text = ""
                m.attachments = [Attachment(id: "img\(id)", name: "photo.jpg", type: "image/jpeg",
                                            w: 1200, h: 900)]
            }
            return m
        }
    }

    private func model(_ n: Int, threadID: String, base: Int64) -> (ChatFeedModel, ChatThread) {
        let inst = SavedInstance(origin: "https://example.invalid",
                                 deviceToken: "tok", screenName: "Paul",
                                 userPub: "", userPriv: "")
        let thread = ChatThread(id: threadID, kind: "dm", title: threadID,
                                preview: "", lastAt: 0, unread: false,
                                pinned: false, hidden: false,
                                members: [], threadKeyB64: "")
        let model = ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
        model._testInject(messages: longHistory(n, base: base))
        return (model, thread)
    }

    private final class Settle { var at: UInt64? }

    private func feed(_ m: ChatFeedModel, _ t: ChatThread, app: MacAppState,
                      settle: Settle) -> AnyView {
        AnyView(NativeFeedView(model: m, thread: t, myUserId: "me", isGroup: true,
                               isActive: true, roster: [], app: app,
                               mentionAvatar: { _ in nil },
                               onSettled: { if settle.at == nil { settle.at = Self.cpuNow() } })
            .environmentObject(app)
            .id(t.id))
    }

    private static func cpuNow() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    private func cpuMs(since start: UInt64) -> Double { Double(Self.cpuNow() - start) / 1_000_000 }

    // Pumps until `settle` fires (or the deadline), returning main-thread CPU
    // milliseconds from `start` to the settle — nil if it never settled.
    private func pumpUntilSettled(_ settle: Settle, from start: UInt64,
                                  timeout: TimeInterval = 20) -> Double? {
        let until = Date().addingTimeInterval(timeout)
        while settle.at == nil, Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return settle.at.map { Double($0 - start) / 1_000_000 }
    }

    private func median(_ xs: [Double]) -> Double {
        let s = xs.sorted()
        return s.isEmpty ? .nan : s[s.count / 2]
    }

    private func fmt(_ x: Double) -> String { String(format: "%.1f", x) }

    // Switch back and forth between two n-row chats in one window, the way
    // the sidebar does (a fresh NativeFeedView per thread, identity by id),
    // and time each switch until the new feed reports settled. Then read the
    // settled feed's idle cost (measureIdle).
    private func measureSwitches(rows n: Int, switches: Int = 6) {
        let app = MacAppState()
        let a = model(n, threadID: "A", base: 10_000)
        let b = model(n, threadID: "B", base: 50_000)
        let first = Settle()
        let mountStart = Self.cpuNow()
        let host = NSHostingView(rootView: Host(knobs: knobs, feed: feed(a.0, a.1, app: app, settle: first)))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 760, height: 720),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        guard let firstMs = pumpUntilSettled(first, from: mountStart) else {
            return XCTFail("the first chat never settled (\(n) rows)")
        }
        report("first-mount rows=\(n) cpuMs=\(fmt(firstMs))")
        pump(0.6)

        var costs: [Double] = []
        for i in 0..<switches {
            let (m, t) = i % 2 == 0 ? b : a
            let settle = Settle()
            let start = Self.cpuNow()
            host.rootView = Host(knobs: knobs, feed: feed(m, t, app: app, settle: settle))
            guard let ms = pumpUntilSettled(settle, from: start) else {
                XCTFail("switch \(i) to \(t.id) never settled (\(n) rows)")
                break
            }
            costs.append(ms)
            // Let the outgoing feed's teardown and any trailing verify round
            // finish outside the next measurement.
            pump(0.6)
            if let sv = Self.feedScrollView(in: host) {
                XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12,
                               "switch \(i) (\(n) rows) did not land flush")
            }
        }
        report("switch rows=\(n) medianCPUms=\(fmt(median(costs))) all=\(costs.map { Int($0) })")
        if let sv = Self.feedScrollView(in: host) { measureIdle(sv, rows: n) }
    }

    // A settled feed should go QUIET: no main-thread work and no row probes
    // while nothing changes. The original lazy-stack beachballs (PR #1541's
    // "lazy-row invalidation loop") would show here as a stack that keeps
    // burning CPU and re-running probes after it has landed — so idle is
    // read at rest, after a Text Size change, and after a window resize.
    private func measureIdle(_ sv: NSScrollView, rows n: Int) {
        func idle(_ label: String) {
            pump(1.0) // let the trigger's own settle rounds finish first
            let probes = NativeFeedView._testProbeRuns
            let start = Self.cpuNow()
            pump(1.0)
            report("idle-\(label) rows=\(n) cpuMs=\(fmt(cpuMs(since: start))) probes=\(NativeFeedView._testProbeRuns - probes)")
        }
        idle("rest")
        var probes = NativeFeedView._testProbeRuns
        var start = Self.cpuNow()
        knobs.fontSize = 18
        pump(1.5)
        report("textsize rows=\(n) cpuMs=\(fmt(cpuMs(since: start))) probes=\(NativeFeedView._testProbeRuns - probes)")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12, "Text Size change (\(n) rows) did not stay flush")
        idle("textsize")
        knobs.fontSize = 15
        pump(1.5)
        probes = NativeFeedView._testProbeRuns
        start = Self.cpuNow()
        resizeWindow(by: -160)
        pump(1.5)
        report("resize rows=\(n) cpuMs=\(fmt(cpuMs(since: start))) probes=\(NativeFeedView._testProbeRuns - probes)")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12, "window resize (\(n) rows) did not stay flush")
        idle("resize")
    }

    // One arrival on a revealed n-row feed, timed over the pin's whole
    // landing (a fixed window: the gentle loop never re-reveals, so there is
    // no settle signal to stop on).
    private func measureArrivals(rows n: Int) {
        let (m, t) = model(n, threadID: "A", base: 10_000)
        let sv = mount(m, t, width: 760)
        pump(1.0)
        var costs: [Double] = []
        for i in 0..<4 {
            let start = Self.cpuNow()
            m._testInject(messages: m.messages + [message(90_000 + Int64(i), "Arrival \(i) — see you there.")])
            pump(1.0)
            costs.append(cpuMs(since: start))
            XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 12, "arrival \(i) did not land flush")
        }
        report("arrival rows=\(n) medianCPUms=\(fmt(median(costs))) all=\(costs.map { Int($0) })")
    }

    // How far the reader's spot moves when they scroll back — the cost a
    // stack's height ESTIMATES impose. Sixty ordinary rows plus a tall
    // newest message; the reader scrolls up `up` points and should stay
    // exactly there. (A programmatic clip scroll, like scrollUp elsewhere.)
    private func measureScrollback() {
        for tall in [false, true] {
            for up: CGFloat in [600, 1600] {
                let (m, t) = makeModel(history() + (tall ? [message(900, wall(lines: 60))] : []))
                let sv = mount(m, t)
                let want = offset(sv) - up
                scrollUp(sv, by: up)
                pump(0.5)
                report("scrollback tall=\(tall) up=\(Int(up)) drift=\(Int(offset(sv) - want))")
                retireWindow()
            }
        }
    }

    // Three layouts, one process: "all" is the eager VStack over every
    // loaded row (the feed before the render window), "window" the shipping
    // default, "lazy" the pre-fd890a5e LazyVStack over every loaded row.
    private func mode(_ name: String) {
        NativeFeedView._testLazyStack = name == "lazy"
        NativeFeedView._testWindowRows = name == "window" ? 60 : Int.max
        modeName = name
    }
    private var modeName = "window"

    override func setUp() {
        super.setUp()
        mode("window")
    }

    // Measurements, not regressions: about a minute (three with the
    // comparison layouts) of long feeds mounted back to back, so they run
    // only on request:
    //   env TEST_RUNNER_FEEDSCALE=1 ./tools/dev test macfeed
    //   env TEST_RUNNER_FEEDSCALE=compare ./tools/dev test macfeed
    // (xcodebuild hands TEST_RUNNER_-prefixed variables to the test host.)
    // Run in the default suite they were also followed, three runs of
    // three, by WebFileUploadTests crashing in its open-panel helper later
    // in the same process — each class passes alone and together, cause
    // not found (2026-10-04).
    private func measuring(_ name: String = "window") throws {
        let asked = ProcessInfo.processInfo.environment["FEEDSCALE"]
        try XCTSkipUnless(asked == "compare" || (asked == "1" && name == "window"),
                          "FeedScaleTests run with TEST_RUNNER_FEEDSCALE=1 (or =compare)")
        mode(name)
    }

    func testWindow200() throws { try measuring(); measureSwitches(rows: 200) }
    func testWindow1000() throws { try measuring(); measureSwitches(rows: 1000) }
    func testWindowArrivals1000() throws { try measuring(); measureArrivals(rows: 1000) }
    func testWindowScrollback() throws { try measuring(); measureScrollback() }

    func testAllRows200() throws { try measuring("all"); measureSwitches(rows: 200) }
    func testAllRows1000() throws { try measuring("all"); measureSwitches(rows: 1000) }
    func testAllRowsArrivals1000() throws { try measuring("all"); measureArrivals(rows: 1000) }
    func testAllRowsScrollback() throws { try measuring("all"); measureScrollback() }

    func testLazy200() throws { try measuring("lazy"); measureSwitches(rows: 200) }
    func testLazy1000() throws { try measuring("lazy"); measureSwitches(rows: 1000) }
    func testLazyArrivals1000() throws { try measuring("lazy"); measureArrivals(rows: 1000) }
    func testLazyScrollback() throws { try measuring("lazy"); measureScrollback() }
}
