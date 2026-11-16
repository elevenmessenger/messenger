import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 FeedTableView's contract (docs/feed-engine-spec.md § Invariants), each
// claim counted or measured off the real NSScrollView in an off-screen
// window — no clock is read for any pass/fail.
@MainActor
final class FeedTableTests: MacFeedTestCase {

    // A stand-in row: `lines` lines of text, so heights vary like messages do.
    private struct Row: View {
        let id: Int64
        let lines: Int
        var body: some View {
            Text((0..<lines).map { "row \(id) line \($0), long enough to wrap in a narrow window" }
                    .joined(separator: "\n"))
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
        }
    }

    private struct Host: View {
        @ObservedObject var data: Data
        let controller: FeedTableController
        var body: some View {
            let rows = data.rows // a snapshot, as NativeFeedView's closure holds
            FeedTableView(items: rows.map { FeedTableItem(id: $0.id, key: $0.lines) },
                          controller: controller) { i in
                data.lastBuilt = rows[i].id
                return Row(id: rows[i].id, lines: rows[i].lines)
            }
        }
    }

    private final class Data: ObservableObject {
        @Published var rows: [(id: Int64, lines: Int)]
        var lastBuilt: Int64?
        init(_ rows: [(id: Int64, lines: Int)]) { self.rows = rows }
    }

    private func rows(_ range: ClosedRange<Int64>) -> [(id: Int64, lines: Int)] {
        range.map { ($0, Int($0 % 4) + 1) }
    }

    override func setUp() {
        super.setUp()
        FeedTableCoordinator._testForgetHeights() // each test measures from cold
    }

    private func mountTable(_ data: Data) -> (FeedTableController, NSScrollView) {
        let controller = FeedTableController()
        let host = NSHostingView(rootView: Host(data: data, controller: controller))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 520, height: 640),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.5)
        guard let sv = controller._testScrollView else {
            XCTFail("the table never mounted")
            fatalError()
        }
        return (controller, sv)
    }

    private func tableEnd(_ sv: NSScrollView) -> CGFloat {
        // With the content insets (the breathing room below the newest row).
        (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height + sv.contentInsets.bottom
    }

    // The y of a row's top, relative to the viewport's top.
    private func screenY(of row: Int, _ sv: NSScrollView) -> CGFloat {
        guard let table = sv.documentView as? NSTableView else { return .nan }
        return table.rect(ofRow: row).minY - sv.contentView.bounds.minY
    }

    func testOpensFollowingAtTheNewestRow() {
        let (c, sv) = mountTable(Data(rows(1...200)))
        XCTAssertTrue(c.isFollowing)
        XCTAssertGreaterThan(tableEnd(sv), 2000, "two hundred rows overflow the viewport")
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1)
    }

    // The arrival gate: one new row is measured and drawn once, the rows
    // already there aren't touched, and a following reader lands flush in
    // the same pass — no settle loop to wait out.
    func testArrivalWhileFollowingBuildsOneRowAndLandsFlush() {
        let data = Data(rows(1...200))
        let (c, sv) = mountTable(data)
        FeedTableCoordinator._testRowsBuilt = 0
        FeedTableCoordinator._testRowsMeasured = 0

        data.rows.append((201, 3))
        pump(0.1)

        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 1, "only the new row is measured")
        XCTAssertLessThanOrEqual(FeedTableCoordinator._testRowsBuilt, 1, "only the new row is drawn")
        XCTAssertTrue(c.isFollowing)
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1, "flush after the arrival")
    }

    // A reader scrolled back is never moved by arrivals.
    func testArrivalWhileReadingHistoryLeavesTheReaderAlone() {
        let data = Data(rows(1...200))
        let (c, sv) = mountTable(data)
        scrollUp(sv, by: 1500)
        pump(0.1)
        XCTAssertFalse(c.isFollowing, "scrolling up stops following")
        let before = offset(sv)

        data.rows.append(contentsOf: rows(201...205))
        pump(0.1)

        XCTAssertEqual(offset(sv), before, accuracy: 0.5)
        XCTAssertFalse(c.isFollowing)
    }

    // A page of history at the top: the row the reader is looking at stays
    // exactly where it was on screen.
    func testPrependKeepsTheReadersRowInPlace() {
        let data = Data(rows(101...200))
        let (_, sv) = mountTable(data)
        scrollUp(sv, by: 800)
        pump(0.1)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        let topRow = table.row(at: NSPoint(x: 1, y: sv.contentView.bounds.minY + 1))
        let id = data.rows[topRow].id
        let y = screenY(of: topRow, sv)

        data.rows.insert(contentsOf: rows(1...100), at: 0)
        pump(0.1)

        let now = data.rows.firstIndex { $0.id == id }!
        XCTAssertEqual(screenY(of: now, sv), y, accuracy: 0.5)
    }

    // One row changes what it draws (an edit, a card arriving, an echo
    // confirming a send): that row alone is re-measured and redrawn, and a
    // following reader stays flush even though it grew.
    func testOneRowChangingRedrawsOnlyThatRow() {
        let data = Data(rows(1...200))
        let (c, sv) = mountTable(data)
        FeedTableCoordinator._testRowsBuilt = 0
        FeedTableCoordinator._testRowsMeasured = 0

        data.rows[199].lines = 12
        pump(0.1)

        // On screen, it keeps its host and reports its own new height.
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0)
        XCTAssertEqual(FeedTableCoordinator._testRowsBuilt, 0)
        XCTAssertEqual((sv.documentView as? NSTableView)?.rect(ofRow: 199).height ?? 0, 12 * 16, accuracy: 60)
        XCTAssertTrue(c.isFollowing)
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1)
    }

    // A republish that changes nothing does nothing.
    func testIdenticalRepublishBuildsNothing() {
        let data = Data(rows(1...200))
        _ = mountTable(data)
        FeedTableCoordinator._testRowsBuilt = 0
        FeedTableCoordinator._testRowsMeasured = 0

        data.rows = data.rows
        pump(0.1)

        XCTAssertEqual(FeedTableCoordinator._testRowsBuilt, 0)
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0)
    }

    // Opening a long history measures and draws about a viewport, not the
    // whole list (the spec's thread-switch budget).
    func testOpenDrawsAboutOneViewport() {
        FeedTableCoordinator._testRowsBuilt = 0
        _ = mountTable(Data(rows(1...2000)))
        XCTAssertLessThan(FeedTableCoordinator._testRowsBuilt, 60,
                          "\(FeedTableCoordinator._testRowsBuilt) rows drawn for a 640pt window")
    }

    // NSTableView needs every row's height up front, so a first open measures
    // the loaded history once — and switching back measures nothing (the
    // heights are shared across mounts, keyed on what each row draws).
    func testSwitchingBackMeasuresNothing() {
        FeedTableCoordinator._testRowsMeasured = 0
        _ = mountTable(Data(rows(1...200)))
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 200, "a cold open measures each row once")
        retireWindow()

        FeedTableCoordinator._testRowsMeasured = 0
        _ = mountTable(Data(rows(1...200)))
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0, "a warm open measures nothing")
    }

    // The composer growing shortens the viewport: a following reader stays
    // flush, in the same pass.
    func testShorterViewportKeepsAFollowingReaderFlush() {
        let (c, sv) = mountTable(Data(rows(1...200)))
        resizeWindow(by: -120)
        pump(0.1)
        XCTAssertTrue(c.isFollowing)
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1)
    }

    // A narrower window re-wraps every row. A reader in history keeps the
    // row they were reading at the top of the viewport.
    func testWidthChangeKeepsTheReadersRow() {
        let data = Data(rows(1...200).map { ($0.id, 3) })
        let (_, sv) = mountTable(data)
        scrollUp(sv, by: 1200)
        pump(0.1)
        guard let table = sv.documentView as? NSTableView else { return XCTFail("no table") }
        let topRow = table.row(at: NSPoint(x: 1, y: sv.contentView.bounds.minY + 1))
        let y = screenY(of: topRow, sv)
        let docBefore = table.frame.height

        var frame = window!.frame
        frame.size.width = 260
        window!.setFrame(frame, display: true)
        pump(0.2)

        XCTAssertGreaterThan(table.frame.height, docBefore + 500, "the rows never re-wrapped — the test lost its subject")
        XCTAssertEqual(screenY(of: topRow, sv), y, accuracy: 1)
    }

    // Jumping to a row stops following and puts that row at the top.
    func testScrollToPutsTheRowAtTheTop() {
        let data = Data(rows(1...200))
        let (c, sv) = mountTable(data)
        c.scrollTo(id: 50)
        pump(0.1)
        XCTAssertFalse(c.isFollowing)
        XCTAssertEqual(screenY(of: 49, sv), sv.contentInsets.top, accuracy: 0.5)
        c.scrollToEnd()
        pump(0.1)
        XCTAssertTrue(c.isFollowing)
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1)
    }

    // ---- reaching the top: it can always fire again --------------------------

    func testNearTopFiresAtTheRevealAndAgainAfterLeaving() {
        let data = Data(rows(1...200))
        let (c, sv) = mountTable(data)
        var fired = 0
        c.onNearTop = { fired += 1; return true }
        c.scrollTo(id: 1)
        pump(0.1)
        XCTAssertEqual(fired, 1, "reaching the top asks for older history")
        scrollUp(sv, by: 50)
        pump(0.1)
        XCTAssertEqual(fired, 1, "once per approach")
        c.nearTopAgain()
        pump(0.1)
        XCTAssertEqual(fired, 2, "a page that added nothing asks again")
        c.scrollToEnd()
        pump(0.1)
        c.scrollTo(id: 1)
        pump(0.1)
        XCTAssertEqual(fired, 3, "leaving and coming back re-arms it (a failed load)")
    }

    // A short chat opens already at the top: the edge is never crossed.
    func testAShortChatAsksForOlderHistoryAtTheReveal() {
        let controller = FeedTableController()
        var fired = 0
        controller.onNearTop = { fired += 1; return true }
        let host = NSHostingView(rootView: Host(data: Data(rows(1...3)), controller: controller))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 520, height: 640),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.6)
        XCTAssertTrue(controller.isSettled)
        XCTAssertEqual(fired, 1)
    }

    // ---- jumping --------------------------------------------------------------

    func testRowVisibilityAndAJumpClampedAtTheEndStillFollows() {
        let data = Data(rows(1...200))
        let (c, _) = mountTable(data)
        XCTAssertTrue(c.isRowVisible(id: 199))
        XCTAssertFalse(c.isRowVisible(id: 50))
        c.scrollTo(id: 199)
        pump(0.1)
        XCTAssertTrue(c.isFollowing, "a jump the end clamps is at the newest message")
        c.scrollTo(id: 50)
        pump(0.1)
        XCTAssertFalse(c.isFollowing)
        XCTAssertTrue(c.isRowVisible(id: 50))
        XCTAssertNotNil(c.readingAnchor, "a jump is a reading position, for the switch away")
    }

    // The jump button waits for real distance (400pt from the end).
    func testFarFromEndOnlyPastItsThreshold() {
        let (c, sv) = mountTable(Data(rows(1...200)))
        XCTAssertFalse(c.isFarFromEnd)
        scrollUp(sv, by: 200)
        pump(0.1)
        XCTAssertFalse(c.isFollowing)
        XCTAssertFalse(c.isFarFromEnd, "a little way up is no reason for the button")
        scrollUp(sv, by: 400)
        pump(0.1)
        XCTAssertTrue(c.isFarFromEnd)
    }

    // ---- a history page mid-fling waits for the fling ------------------------

    func testAPageArrivingDuringALiveScrollWaitsForItToEnd() {
        let data = Data(rows(101...200))
        let (_, sv) = mountTable(data)
        guard let t = sv.documentView as? NSTableView else { return XCTFail("no table") }
        scrollUp(sv, by: 800)
        pump(0.1)
        let before = offset(sv), count = t.numberOfRows
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
        data.rows.insert(contentsOf: rows(1...100), at: 0)
        pump(0.1)
        XCTAssertEqual(t.numberOfRows, count, "held: writing the offset now would kill the fling")
        XCTAssertEqual(offset(sv), before, accuracy: 0.5)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
        pump(0.1)
        XCTAssertEqual(t.numberOfRows, count + 100, "landed when the fling ended")
    }

    // ---- it isn't a control ---------------------------------------------------

    func testTheTableNeverTakesFirstResponder() {
        let (_, sv) = mountTable(Data(rows(1...20)))
        XCTAssertEqual(sv.documentView?.acceptsFirstResponder, false,
                       "a click between messages must not take the caret from the composer")
    }

    // ---- ⌘T's route to a row's menu -------------------------------------------

    func testAWindowlessRowNeverDisplacesTheOneOnScreen() {
        let scope = MessageMenuScope()
        let live = RightClickCatcher(), measuring = RightClickCatcher()
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 100, height: 100),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView?.addSubview(live)
        window = w
        scope.register(7, live)
        scope.register(7, measuring)
        XCTAssertTrue(scope._testCatcher(for: 7) === live)
    }

    func testARowBuiltOffscreenClaimsItsMenuWhenItLands() {
        let scope = MessageMenuScope()
        let catcher = RightClickCatcher()
        scope.register(9, catcher)
        var landed = 0
        catcher.onMovedToWindow = { landed += 1 }
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 100, height: 100),
                         styleMask: [.titled], backing: .buffered, defer: false)
        window = w
        w.contentView?.addSubview(catcher)
        XCTAssertEqual(landed, 1)
    }

    // ---- found by review (2026-11-06) ----------------------------------------

    // A page held back during a fling must not change what the rows on screen
    // are built from: the rows closure has to stay paired with the items.
    func testRowsBuiltDuringAHeldPageAreTheRightRows() {
        let data = Data(rows(101...300))
        let (_, sv) = mountTable(data)
        var wrong: [String] = []
        FeedTableCoordinator._testBuilt = { [data] id in
            if data.lastBuilt != id { wrong.append("item \(id) built from row \(data.lastBuilt ?? -1)") }
        }
        defer { FeedTableCoordinator._testBuilt = nil }
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
        data.rows.insert(contentsOf: rows(1...100), at: 0)
        pump(0.1)
        // Rows come into view mid-gesture, built while the page is held.
        scrollUp(sv, by: 1500)
        pump(0.2)
        scrollUp(sv, by: 1500)
        pump(0.2)
        XCTAssertEqual(wrong, [])
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
        pump(0.1)
    }

    // Rows of mixed heights leaving and returning, so AppKit's cell pool hands
    // parked rows back into different cells: every row on screen holds exactly
    // one hosted view.
    func testNoRowOnScreenIsLeftEmptyByRecycling() {
        let tall = rows(1...300).map { (id: $0.id, lines: $0.id % 7 == 0 ? 14 : 1) }
        let (_, sv) = mountTable(Data(tall))
        guard let t = sv.documentView as? NSTableView else { return XCTFail("no table") }
        for step in [900, -500, 1400, -1100, 700, -300, 1600, -1500, 400, -200, 1200, -900] as [CGFloat] {
            scrollUp(sv, by: step)
            pump(0.05)
            let range = t.rows(in: sv.contentView.bounds)
            for row in range.location..<(range.location + range.length) {
                let cell = t.view(atColumn: 0, row: row, makeIfNecessary: false)
                XCTAssertEqual(cell?.subviews.count, 1, "row \(row) has no hosted view (step \(step))")
            }
        }
    }

    // Reaching a state through a reload (a delete and an edit and arrivals in
    // one publish) draws exactly what opening that state fresh draws.
    func testAReloadDrawsTheSameAsAFreshOpen() {
        func pixels(_ sv: NSScrollView) -> Foundation.Data? {
            sv.layoutSubtreeIfNeeded()
            guard let b = sv.bitmapImageRepForCachingDisplay(in: sv.bounds) else { return nil }
            sv.cacheDisplay(in: sv.bounds, to: b)
            return b.representation(using: .png, properties: [:])
        }
        let start = rows(1...100)
        var end = start
        end.removeAll { $0.id == 40 }                 // a delete…
        end[end.count - 3].lines = 5                  // …an edit on a row on screen…
        end.append((id: 101, lines: 2))               // …and an arrival, in one publish
        let data = Data(start)
        let (_, sv) = mountTable(data)
        data.rows = end
        pump(0.4)
        let reloaded = pixels(sv)
        retireWindow()
        FeedTableCoordinator._testForgetHeights()
        let (_, fresh) = mountTable(Data(end))
        pump(0.4)
        XCTAssertEqual(pixels(fresh), reloaded, "the reload left stale content on screen")
    }

    // Jump to latest lands on the real end even when rows that arrived while
    // reading hadn't been measured, and the reader is following again.
    func testAnimatedScrollToEndLandsAndFollows() {
        let data = Data(rows(1...200))
        let (c, sv) = mountTable(data)
        scrollUp(sv, by: 1500)
        pump(0.1)
        data.rows.append(contentsOf: (201...206).map { (id: Int64($0), lines: 9) })
        pump(0.1)
        c.scrollToEnd(animated: true)
        pump(0.5)
        XCTAssertTrue(c.isFollowing, "the animation read as the reader leaving")
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1)
        data.rows.append((id: 207, lines: 2))
        pump(0.1)
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1, "and it follows the next arrival")
    }

    // A refused ask (not ready, a page already loading) stays armed: a chat too
    // short to scroll away from the top couldn't otherwise ask again.
    func testARefusedAskForOlderHistoryCanAskAgain() {
        let (c, _) = mountTable(Data(rows(1...3)))
        pump(0.1)
        var asked = 0, accept = false
        c.onNearTop = { asked += 1; return accept }
        c.nearTopAgain()
        pump(0.1)
        XCTAssertEqual(asked, 1)
        accept = true
        c.nearTopAgain()
        pump(0.1)
        XCTAssertEqual(asked, 2, "the refusal left it armed")
        c.nearTopAgain()
        pump(0.1)
        XCTAssertEqual(asked, 3)
    }

    // Row ids repeat across spaces: a row keeps nothing from another chat's row
    // with the same id.
    func testHeightsAreRememberedPerChat() {
        struct Scoped: View {
            let scope: String
            let lines: Int
            let controller: FeedTableController
            var body: some View {
                FeedTableView(items: [FeedTableItem(id: 7, key: 1)], controller: controller, heightScope: scope) { _ in
                    Row(id: 7, lines: lines)
                }
            }
        }
        func height(scope: String, lines: Int) -> CGFloat {
            let c = FeedTableController()
            let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 520, height: 640),
                             styleMask: [.titled], backing: .buffered, defer: false)
            w.contentView = NSHostingView(rootView: Scoped(scope: scope, lines: lines, controller: c))
            w.orderFront(nil)
            window = w
            pump(0.4)
            let h = (c._testScrollView?.documentView as? NSTableView)?.rect(ofRow: 0).height ?? 0
            retireWindow()
            return h
        }
        let short = height(scope: "space A|t", lines: 1)
        // The same id and the same key in another space, drawing something taller.
        let tall = height(scope: "space B|t", lines: 8)
        XCTAssertGreaterThan(tall, short + 50, "another chat's height leaked (\(short), \(tall))")
    }
}
