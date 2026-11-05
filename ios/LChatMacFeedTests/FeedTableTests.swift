import AppKit
import SwiftUI
import XCTest

@testable import Eleven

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
            FeedTableView(items: data.rows.map { FeedTableItem(id: $0.id, key: $0.lines) },
                          controller: controller) { i in
                Row(id: data.rows[i].id, lines: data.rows[i].lines)
            }
        }
    }

    private final class Data: ObservableObject {
        @Published var rows: [(id: Int64, lines: Int)]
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
        XCTAssertEqual(screenY(of: 49, sv), 0, accuracy: 0.5)
        c.scrollToEnd()
        pump(0.1)
        XCTAssertTrue(c.isFollowing)
        XCTAssertEqual(offset(sv), tableEnd(sv), accuracy: 1)
    }
}
