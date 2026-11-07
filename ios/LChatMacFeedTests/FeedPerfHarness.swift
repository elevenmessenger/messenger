import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The perf harness: the REAL NativeFeedView mounted the way the app mounts
// it — behind the container's `.equatable()`, re-initialised by container
// publishes, and (with `chrome`) under RootView's own window-level modifiers
// (RootWindowChrome + DetailDropNet, shared with RootView, never copied) —
// then driven by the triggers a member actually causes: a thread switch, a
// first open, an arrival, a keystroke, a presence/sidebar publish, an
// unrelated MacAppState publish, scroll-back widening the render window, a
// Text Size change.
//
// Each trigger is read two ways (Tally):
// - COUNTS, from the app's DEBUG counters (NativeFeedView._test*,
//   WindowPreferenceCounters): rows built, feed passes, preference combines.
//   Deterministic, so FeedPerfGateTests can gate on them on any machine.
// - The MAIN THREAD's CPU time (CLOCK_THREAD_CPUTIME_ID — the tests run on
//   main), not wall time: the settle loops wait on asyncAfter beats, and wall
//   time would mostly measure those sleeps. Machine-dependent, so absolute
//   values are only ever compared on one machine (./tools/dev perf mac) and
//   gates use ratios at most.
//
// Why this exists, and how to read it: docs/performance.md.
@MainActor
class FeedPerfTestCase: MacFeedTestCase {
    override var containerUnderTest: Bool? { false } // the matrix picks with setLayout

    struct Tally {
        var cpuMs = 0.0
        var feedPasses = 0
        var rowBodies = 0
        var gatherFilters = 0
        var tooltipReduces = 0
        var profileReduces = 0
        // One per laid-out row per layout pass (the rows' geometry probes):
        // the layout work a trigger costs, which a row Equatable skip doesn't
        // hide — a Text Size change builds no rows but re-lays every one.
        var probes = 0

        static func now() -> Tally {
            Tally(cpuMs: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000,
                  feedPasses: NativeFeedView._testFeedPasses,
                  rowBodies: NativeFeedView._testRowBodies,
                  gatherFilters: NativeFeedView._testGatherFilters,
                  tooltipReduces: WindowPreferenceCounters.railTooltipReduces,
                  profileReduces: WindowPreferenceCounters.railProfileReduces,
                  probes: NativeFeedView._testProbeRuns)
        }

        static func - (a: Tally, b: Tally) -> Tally {
            Tally(cpuMs: a.cpuMs - b.cpuMs, feedPasses: a.feedPasses - b.feedPasses,
                  rowBodies: a.rowBodies - b.rowBodies, gatherFilters: a.gatherFilters - b.gatherFilters,
                  tooltipReduces: a.tooltipReduces - b.tooltipReduces,
                  profileReduces: a.profileReduces - b.profileReduces,
                  probes: a.probes - b.probes)
        }
    }

    // Repeats of one trigger: the median CPU tames scheduler noise; the
    // counts take their WORST repeat, because a gate on counts is a promise
    // about every occurrence, not the typical one.
    struct Reading {
        let runs: [Tally]
        var cpuMs: Double { let s = runs.map(\.cpuMs).sorted(); return s.isEmpty ? .nan : s[s.count / 2] }
        var feedPasses: Int { runs.map(\.feedPasses).max() ?? 0 }
        var rowBodies: Int { runs.map(\.rowBodies).max() ?? 0 }
        var gatherFilters: Int { runs.map(\.gatherFilters).max() ?? 0 }
        var tooltipReduces: Int { runs.map(\.tooltipReduces).max() ?? 0 }
        var profileReduces: Int { runs.map(\.profileReduces).max() ?? 0 }
        // Layout passes vary by a settle round between repeats, so the probe
        // count reads as the median, like CPU.
        var probes: Int { let s = runs.map(\.probes).sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
    }

    // ---- the stage: a stand-in for NativeChatView -------------------------

    // What the real container's publishes look like to the feed: `current`
    // is the sidebar selection (a new feed per thread, identity by id), and
    // `beat` is a ThreadStore publish — a presence beat, a sidebar preview
    // changing after a message in ANOTHER chat — which re-inits the feed
    // with only sidebar-only fields changed.
    final class Stage: ObservableObject {
        @Published var current = 0
        @Published var beat = 0
    }

    final class SettleBox { var settled = false }

    private struct StageHost: View {
        @ObservedObject var stage: Stage
        @ObservedObject var knobs: Knobs
        // Observed like NativeChatView observes it, so an unrelated publish
        // re-inits the feed exactly as it does in the app.
        @EnvironmentObject var app: MacAppState
        let feeds: [(ChatFeedModel, ChatThread)]
        let chrome: Bool
        let railTooltip: RailTooltipModel
        let detailFrame: LiveFrame
        let settle: SettleBox

        var body: some View {
            let (model, base) = feeds[stage.current]
            let thread = beaten(base)
            let feed = NativeFeedView(model: model, thread: thread, myUserId: "me", isGroup: true,
                                      isActive: true, roster: [], app: app,
                                      mentionAvatar: { _ in nil },
                                      onSettled: { [settle] in settle.settled = true })
                .equatable()
                .id(base.id)
                .environment(\.chatFontSize, knobs.fontSize)
            if chrome {
                // NativeChatView writes the profile-footer preference over
                // its whole surface (feed included); mirrored so the root's
                // read sees what it sees in the app.
                feed.preference(key: RailProfileAvatarKey.self, value: nil)
                    .modifier(DetailDropNet(app: app, detailFrame: detailFrame))
                    .modifier(RootWindowChrome(railTooltip: railTooltip))
            } else {
                feed
            }
        }

        // The publish's only change: a sidebar-only field NativeFeedView.==
        // ignores.
        private func beaten(_ t: ChatThread) -> ChatThread {
            var t = t
            t.preview = "beat \(stage.beat)"
            return t
        }
    }

    struct Fixture {
        let stage: Stage
        let feeds: [(ChatFeedModel, ChatThread)]
        let app: MacAppState
        let host: NSView
        let settle: SettleBox
        var model: ChatFeedModel { feeds[stage.current].0 }
    }

    // ---- knobs a scenario turns ------------------------------------------

    private var savedTheme: Any?
    private var themeTouched = false

    // The theme is an @AppStorage read (UserDefaults.standard), so set it
    // BEFORE mounting; restored in tearDown, not a defer, so a failing test
    // can't leak "gather" into every class after it.
    func setTheme(_ name: String) {
        if !themeTouched {
            savedTheme = UserDefaults.standard.object(forKey: "nativeTheme")
            themeTouched = true
        }
        UserDefaults.standard.set(name, forKey: "nativeTheme")
    }

    // "window" = the shipping render window; "all" = every loaded row (the
    // feed's layout before #1573, a stand-in for main's).
    // "window" = the shipping SwiftUI stack; "all" = that stack with no
    // render window; "table" = the AppKit table container (FeedTableView,
    // Debug flag) — which builds rows outside FeedRow, so its rows-built and
    // probe columns read 0: compare its CPU column with "window".
    func setLayout(_ layout: String) {
        NativeFeedView._testWindowRows = layout == "all" ? Int.max : 60
        NativeFeedView._testForceTable = layout == "table"
    }

    override func tearDown() {
        retireWindow()
        NativeFeedView._testWindowRows = 60
        if themeTouched {
            if let savedTheme { UserDefaults.standard.set(savedTheme, forKey: "nativeTheme") }
            else { UserDefaults.standard.removeObject(forKey: "nativeTheme") }
            themeTouched = false
        }
        knobs.fontSize = 15
        super.tearDown()
    }

    // ---- content ---------------------------------------------------------

    // A long thread that looks like a real one (FeedScaleTests' shape):
    // mostly short lines, a wall of text every 25th row, a photo every 15th
    // (laid out from its w/h — the blob never loads here).
    func longHistory(_ n: Int, base: Int64) -> [ChatFeedModel.Message] {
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

    private func longModel(_ n: Int, threadID: String, base: Int64) -> (ChatFeedModel, ChatThread) {
        let inst = SavedInstance(origin: "https://example.invalid", deviceToken: "tok",
                                 screenName: "Paul", userPub: "", userPriv: "")
        let thread = ChatThread(id: threadID, kind: "group", title: threadID, preview: "",
                                lastAt: 0, unread: false, pinned: false, hidden: false,
                                members: [], threadKeyB64: "")
        let model = ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
        model._testInject(messages: longHistory(n, base: base))
        // 🤖 Hold the history: a parked model trims itself back to a
        // fresh-open size (trimHistoryIfIdle), so without this the first
        // switch quietly turned both "1,000-row" chats into short ones and
        // every later reading measured those instead (the first matrix run
        // did exactly that — all its 1,000÷200 ratios read ×1.0). Loaded
        // history this long is real: a reader scrolled back (the anchor
        // hold), or a first open after a long catch-up.
        model.setTrimHold("perf-harness", true)
        return (model, thread)
    }

    // ---- mounting --------------------------------------------------------

    // Two n-row chats on one stage, the first mounted and pumped until its
    // opening pin lands. `chrome` adds RootView's window-level modifiers.
    func mountStage(rows n: Int, chrome: Bool = true) -> Fixture {
        retireWindow()
        let app = MacAppState()
        let stage = Stage()
        let settle = SettleBox()
        let feeds = [longModel(n, threadID: "A", base: 10_000), longModel(n, threadID: "B", base: 50_000)]
        let root = StageHost(stage: stage, knobs: knobs, feeds: feeds, chrome: chrome,
                             railTooltip: RailTooltipModel(), detailFrame: LiveFrame(), settle: settle)
            .environmentObject(app)
        let host = NSHostingView(rootView: root)
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 760, height: 720),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        let f = Fixture(stage: stage, feeds: feeds, app: app, host: host, settle: settle)
        pumpUntilSettled(f)
        pump(0.5)
        return f
    }

    @discardableResult
    // 🤖 A generous deadline: gather over 1,000 laid-out rows (the all-rows
    // matrix) spends ~20s of main-thread CPU on ONE switch in Debug — slow is
    // the reading there, not a failure.
    func pumpUntilSettled(_ f: Fixture, timeout: TimeInterval = 60) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while !f.settle.settled, Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return f.settle.settled
    }

    // ---- reading a trigger -----------------------------------------------

    // Quiesce, count, fire, pump `window` seconds (long enough for the
    // trigger's settle rounds to finish), count again — `repeats` times.
    func read(repeats: Int, window: TimeInterval, quiesce: TimeInterval = 0.3,
              _ trigger: (Int) -> Void) -> Reading {
        var runs: [Tally] = []
        for i in 0..<repeats {
            pump(quiesce)
            let before = Tally.now()
            trigger(i)
            pump(window)
            runs.append(Tally.now() - before)
        }
        return Reading(runs: runs)
    }

    // ---- the triggers ----------------------------------------------------

    // Two unrecorded switches first: the first visit to each thread costs
    // several times a later one (measured: 3,000ms then ~650ms over 1,000
    // all-rows feeds — text layout caches warming), and the switch a member
    // makes all day is the warm one.
    func switchThread(_ f: Fixture) -> Reading {
        for _ in 0..<2 {
            f.settle.settled = false
            f.stage.current ^= 1
            pumpUntilSettled(f)
            pump(0.4)
        }
        return read(repeats: 4, window: 0.4) { _ in
            f.settle.settled = false
            f.stage.current ^= 1
            XCTAssertTrue(pumpUntilSettled(f), "a thread switch never settled")
        }
    }

    func arrival(_ f: Fixture) -> Reading {
        read(repeats: 4, window: 0.8) { i in
            let m = f.model
            m._testInject(messages: m.messages + [message(90_000 + Int64(i), "Arrival \(i) — see you there.")])
        }
    }

    // An arrival through the live fold (ChatFeedModel._testFoldLive): what
    // the app's socket path publishes, change-log entry included. `arrival`
    // above replaces the whole list — the same publish for the SwiftUI stack,
    // but a full rebuild for a container that reads the change log.
    func arrivalLive(_ f: Fixture) -> Reading {
        read(repeats: 4, window: 0.8) { i in
            f.model._testFoldLive(message(95_000 + Int64(i), "Live arrival \(i) — on my way."))
        }
    }

    func keystroke(_ f: Fixture) -> Reading {
        guard let field = composerTextView(in: f.host) else {
            XCTFail("no composer text view under the stage")
            return Reading(runs: [])
        }
        return read(repeats: 5, window: 0.3) { _ in
            field.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    func presencePublish(_ f: Fixture) -> Reading {
        read(repeats: 5, window: 0.3) { _ in f.stage.beat += 1 }
    }

    // ⌘K's palette rows: published often, drawn nowhere near the feed.
    func unrelatedAppPublish(_ f: Fixture) -> Reading {
        read(repeats: 5, window: 0.3) { _ in f.app.nativeChats = [] }
    }

    func textSizeChange(_ f: Fixture) -> Reading {
        read(repeats: 3, window: 1.2) { i in knobs.fontSize = i % 2 == 0 ? 16 : 15 }
    }

    // The reader scrolls back to the top of what is laid out — under the
    // render window, a widen by one window's worth of rows already in memory.
    func scrollBack(_ f: Fixture) -> Reading {
        read(repeats: 2, window: 1.0) { _ in
            guard let sv = Self.feedScrollView(in: f.host) else { return XCTFail("no feed scroll view") }
            scrollUp(sv, by: offset(sv) - 150)
        }
    }

    // A fresh mount of an n-row chat until its opening pin lands.
    func firstOpen(rows n: Int, chrome: Bool = true) -> Reading {
        var runs: [Tally] = []
        for _ in 0..<3 {
            retireWindow()
            pump(0.3)
            let before = Tally.now()
            _ = mountStage(rows: n, chrome: chrome)
            runs.append(Tally.now() - before)
        }
        return Reading(runs: runs)
    }

    // The main composer: the editable NSTextView (MacComposerField's
    // ComposerTextView). insertText goes through its delegate exactly like
    // typing does, so the draft binding and every view reading it update.
    func composerTextView(in root: NSView) -> NSTextView? {
        if let tv = root as? NSTextView, tv.isEditable { return tv }
        for v in root.subviews { if let hit = composerTextView(in: v) { return hit } }
        return nil
    }

    // ---- reporting -------------------------------------------------------

    // One JSON line per reading, prefixed `PERF ` — ./tools/dev perf mac
    // reads them back out of xcodebuild's output.
    func report(_ scenario: String, theme: String, layout: String, rows: Int, chrome: Bool = true,
                _ r: Reading) {
        let fields: [String: Any] = [
            "scenario": scenario, "theme": theme, "layout": layout, "rows": rows, "chrome": chrome,
            "cpuMs": (r.cpuMs * 100).rounded() / 100,
            "cpuAll": r.runs.map { ($0.cpuMs * 10).rounded() / 10 },
            "rowBodies": r.rowBodies, "feedPasses": r.feedPasses, "gatherFilters": r.gatherFilters,
            "tooltipReduces": r.tooltipReduces, "profileReduces": r.profileReduces,
            "probes": r.probes,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        print("PERF " + (String(data: data, encoding: .utf8) ?? "{}"))
    }
}
