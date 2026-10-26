import AppKit
import SwiftUI
import XCTest
@testable import LChatCore

// 🤖 Gather's row hover, driven through the one tracking view a surface
// carries (MessageHoverTracker.TrackingView) — synthetic pointer events don't
// reach the app in this environment, so the tests call the view's own event
// entry points with real window coordinates. The feed-scale gates (one view
// per feed, two row bodies per move, hover following a scroll) live in
// FeedPerfGateTests.
@MainActor
final class MessageHoverTests: XCTestCase {
    private let actions = MessageActions(onReply: {}, onReplyInThread: {}, onReact: { _ in })

    private func rows(_ ids: [Int64]) -> some View {
        let actions = actions
        return VStack(spacing: 0) {
            ForEach(ids, id: \.self) { id in
                Text("A selectable chat message \(id)").textSelection(.enabled)
                    .frame(height: 60)
                    .modifier(MessageRowHover(enabled: true, id: id, actions: actions))
            }
        }
        .messageHoverSurface()
        .frame(width: 320)
    }

    private func mount(_ view: some View, size: NSSize) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        pump()
        return (window, host)
    }

    func testOneTrackingViewDrivesTheWashAndChipAcrossRows() throws {
        let (window, host) = mount(rows([1, 2, 3]), size: NSSize(width: 320, height: 180))
        defer { window.orderOut(nil) }
        let views = Self.trackingViews(in: host)
        XCTAssertEqual(views.count, 1, "one tracking view for the surface, none per row")
        let view = try XCTUnwrap(views.first)
        let tracker = try XCTUnwrap(view.tracker)
        XCTAssertNil(view.hitTest(.zero), "tracking must preserve text selection and clicks")
        view.updateTrackingAreas()
        let options = try XCTUnwrap(view.trackingAreas.first?.options)
        XCTAssertTrue(options.contains([.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect]))
        XCTAssertEqual(tracker.rows.count, 3, "every row reports its rect")
        XCTAssertEqual(try XCTUnwrap(tracker.rows[1]).width, 320, accuracy: 1,
                       "the hover rect is the full-width row")

        let hidden = try snapshot(host)
        try move(view, toRow: 1, of: tracker)
        pump()
        XCTAssertEqual(tracker.hovered, 1)
        let first = try snapshot(host)
        XCTAssertNotEqual(hidden, first, "entering a row draws its wash and chip")
        // Straight to the next row, no exit in between (a fast move).
        try move(view, toRow: 2, of: tracker)
        pump()
        XCTAssertEqual(tracker.hovered, 2)
        let second = try snapshot(host)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(hidden, second)
        view.mouseExited(with: try event(window, at: .zero))
        pump(0.05)
        XCTAssertNil(tracker.hovered)
        XCTAssertEqual(hidden, try snapshot(host), "leaving the surface hides it at once")
    }

    // Exit events go missing on fast moves: entering the reply pane must clear
    // the feed's hover on its own — one chip per window, like before.
    func testEnteringAnotherSurfaceClearsTheFirstWithoutAnExit() throws {
        let (window, host) = mount(HStack(spacing: 0) { rows([1, 2]); rows([1, 2]) },
                                   size: NSSize(width: 640, height: 120))
        defer { window.orderOut(nil) }
        let views = Self.trackingViews(in: host).sorted {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
        XCTAssertEqual(views.count, 2)
        let left = try XCTUnwrap(views.first?.tracker), right = try XCTUnwrap(views.last?.tracker)
        try move(views[0], toRow: 1, of: left)
        XCTAssertEqual(left.hovered, 1)
        try move(views[1], toRow: 2, of: right)
        XCTAssertNil(left.hovered, "the other surface's hover took the window's one chip")
        XCTAssertEqual(right.hovered, 2)
    }

    // RootView keeps visited spaces mounted at opacity 0 in one ZStack, so a
    // hidden feed's tracking view sits under the visible one and gets the
    // same events. It must stay deaf, or it takes the window's one hover.
    // Seen red (2026-10-04): with TrackingView ignoring `active`, the hidden
    // surface's move (delivered second) cleared the visible one's hover.
    func testAHiddenMountedSurfaceDoesNotTakeTheHover() throws {
        let (window, host) = mount(ZStack {
            rows([1, 2]).opacity(0).messageHoverActive(false)
            rows([1, 2])
        }, size: NSSize(width: 320, height: 120))
        defer { window.orderOut(nil) }
        let views = Self.trackingViews(in: host)
        XCTAssertEqual(views.count, 2)
        let visible = try XCTUnwrap(views.first { $0.active }), hidden = try XCTUnwrap(views.first { !$0.active })
        let shown = try XCTUnwrap(visible.tracker), parked = try XCTUnwrap(hidden.tracker)
        try move(visible, toRow: 1, of: shown)
        try move(hidden, toRow: 1, of: parked)
        XCTAssertEqual(shown.hovered, 1, "a hidden, mounted surface took the visible one's hover")
        XCTAssertNil(parked.hovered)
    }

    // ---- helpers ---------------------------------------------------------

    private func move(_ view: MessageHoverTracker.TrackingView, toRow id: Int64,
                      of tracker: MessageHoverTracker) throws {
        let rect = try XCTUnwrap(tracker.rows[id], "row \(id) has no rect")
        let window = try XCTUnwrap(view.window)
        let at = view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        view.mouseMoved(with: try event(window, at: at))
    }

    private func event(_ window: NSWindow, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
    }

    private func pump(_ duration: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(duration)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    static func trackingViews(in view: NSView) -> [MessageHoverTracker.TrackingView] {
        (view as? MessageHoverTracker.TrackingView).map { [$0] } ?? view.subviews.flatMap(trackingViews)
    }

    private func snapshot(_ view: NSView) throws -> Data {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
