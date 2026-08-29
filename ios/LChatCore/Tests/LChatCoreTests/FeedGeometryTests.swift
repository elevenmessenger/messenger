import CoreGraphics
import XCTest
@testable import LChatCore

// 🤖 The Mac feed's scroll-position arithmetic (FeedGeometry): the reading the
// per-thread scroll memory stores and the prepend re-anchor restores. Pinned
// here because both callers must agree — a drifting reading is a jumping feed.
final class FeedGeometryTests: XCTestCase {

    // A stack of equal rows laid out from `top`, keyed 1…n.
    private func rows(count: Int, height: CGFloat, top: CGFloat) -> [Int64: CGRect] {
        var out: [Int64: CGRect] = [:]
        for i in 0..<count {
            out[Int64(i + 1)] = CGRect(x: 0, y: top + CGFloat(i) * height,
                                       width: 400, height: height)
        }
        return out
    }

    func testPicksTheRowNearestTheViewportCentre() {
        // 7 × 100pt rows from y=50, viewport 800 → centre 400. Row 4 spans
        // 350…450, its midY exactly on the centre line: an unambiguous pick
        // (a tie would only pin dictionary order, which is nothing to pin).
        let r = rows(count: 7, height: 100, top: 50)
        XCTAssertEqual(FeedGeometry.centreRow(rows: r, viewportHeight: 800)?.rowID, 4)
    }

    func testFractionRoundTripsThroughTheViewport() {
        // One row at the very top of a viewport it doesn't fill → fraction 0.
        let top: [Int64: CGRect] = [1: CGRect(x: 0, y: 0, width: 400, height: 100)]
        XCTAssertEqual(FeedGeometry.centreRow(rows: top, viewportHeight: 500)?.fraction, 0)

        // The same row resting on the bottom edge → fraction 1.
        let bottom: [Int64: CGRect] = [1: CGRect(x: 0, y: 400, width: 400, height: 100)]
        XCTAssertEqual(FeedGeometry.centreRow(rows: bottom, viewportHeight: 500)?.fraction, 1)

        // Half way down → 0.5 of the travel (viewport 500 − row 100 = 400).
        let mid: [Int64: CGRect] = [1: CGRect(x: 0, y: 200, width: 400, height: 100)]
        XCTAssertEqual(FeedGeometry.centreRow(rows: mid, viewportHeight: 500)?.fraction ?? 0,
                       0.5, accuracy: 0.0001)
    }

    func testIgnoresRowsOnlyPartlyOnScreen() {
        // Row 1 straddles the top edge and row 3 the bottom; only the
        // fully-visible row 2 is a valid anchor.
        let r: [Int64: CGRect] = [
            1: CGRect(x: 0, y: -60, width: 400, height: 100),
            2: CGRect(x: 0, y: 40, width: 400, height: 100),
            3: CGRect(x: 0, y: 460, width: 400, height: 100),
        ]
        // Viewport 500: row 2 (40…140) is fully visible, row 3 (460…560) is not.
        XCTAssertEqual(FeedGeometry.centreRow(rows: r, viewportHeight: 500)?.rowID, 2)
    }

    func testGiantRowFillingTheScreenAnchorsItsTop() {
        // A code block taller than the viewport: no row is fully visible, so
        // the reading is that row's top rather than nothing at all.
        let r: [Int64: CGRect] = [9: CGRect(x: 0, y: -200, width: 400, height: 1200)]
        let a = FeedGeometry.centreRow(rows: r, viewportHeight: 500)
        XCTAssertEqual(a?.rowID, 9)
        XCTAssertEqual(a?.fraction, 0)
    }

    func testNoReadingWithoutGeometry() {
        XCTAssertNil(FeedGeometry.centreRow(rows: [:], viewportHeight: 500))
        XCTAssertNil(FeedGeometry.centreRow(rows: rows(count: 3, height: 100, top: 0),
                                            viewportHeight: 0))
        // Every row above the viewport (the stranded-offset wedge) reads as
        // nothing — the caller falls back to its own rescue.
        let above: [Int64: CGRect] = [1: CGRect(x: 0, y: -900, width: 400, height: 100)]
        XCTAssertNil(FeedGeometry.centreRow(rows: above, viewportHeight: 500))
    }

    func testNearBottomSlack() {
        // The newest row resting just under the viewport bottom (behind the
        // composer inset) still counts as at-the-bottom.
        XCTAssertTrue(FeedGeometry.isNearBottom(
            lastRow: CGRect(x: 0, y: 700, width: 400, height: 100), viewportHeight: 800))
        XCTAssertTrue(FeedGeometry.isNearBottom(
            lastRow: CGRect(x: 0, y: 840, width: 400, height: 100), viewportHeight: 800))
        // A screenful further down is not.
        XCTAssertFalse(FeedGeometry.isNearBottom(
            lastRow: CGRect(x: 0, y: 1200, width: 400, height: 100), viewportHeight: 800))
        XCTAssertFalse(FeedGeometry.isNearBottom(lastRow: nil, viewportHeight: 800))
    }
}
