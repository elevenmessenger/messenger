import AppKit
import SwiftUI
import XCTest
@testable import LChatCore

@MainActor
final class MessageHoverTests: XCTestCase {
    func testNativeHoverTracksRaisedChipAndRetainsItAcrossTargets() throws {
        let actions = MessageActions(onReply: {}, onReplyInThread: {}, onReact: { _ in })
        let host = NSHostingView(rootView:
            Text("A selectable chat message").textSelection(.enabled)
                .frame(width: 260, height: 80)
                .modifier(MessageHoverActions(actions: actions))
                .padding(40))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 340, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        pump()
        let regions = findRegions(host)
        let message = try XCTUnwrap(regions.max(by: { $0.bounds.width < $1.bounds.width }))
        let chip = try XCTUnwrap(regions.min(by: { $0.bounds.width < $1.bounds.width }))
        XCTAssertEqual(regions.count, 2)
        let messageRect = message.convert(message.bounds, to: host)
        let chipRect = chip.convert(chip.bounds, to: host)
        XCTAssertEqual(chipRect.minY, messageRect.minY - 18, accuracy: 1,
                       "tracking must move upward with the visible chip")
        XCTAssertGreaterThan(chipRect.maxY, messageRect.minY,
                             "message and chip tracking areas must overlap")
        XCTAssertNil(message.hitTest(.zero), "tracking must preserve text selection and clicks")
        message.updateTrackingAreas()
        XCTAssertTrue(message.trackingAreas.contains { $0.options.contains(.mouseEnteredAndExited) })
        let hidden = try snapshot(host)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        message.mouseEntered(with: event)
        pump()
        let shown = try snapshot(host)
        XCTAssertNotEqual(hidden, shown, "entering a message must draw the three buttons")
        chip.mouseEntered(with: event)
        message.mouseExited(with: event)
        pump()
        XCTAssertEqual(shown, try snapshot(host), "leaving text for the chip must keep it visible")
        chip.mouseExited(with: event)
        pump(0.03)
        XCTAssertEqual(hidden, try snapshot(host), "leaving both regions hides the chip without the old 150ms delay")
    }

    func testGatherUsesOneChipAtTheEndOfTheFullRow() throws {
        let actions = MessageActions(onReply: {}, onReplyInThread: {}, onReact: { _ in })
        let message = ChatFeedModel.Message(id: 1, name: "You", text: "Hello", mine: true,
                                            at: 0, edited: false)
        let host = NSHostingView(rootView:
            HStack {
                MessageBubble(message: message, showSender: false, theme: .gather, actions: actions)
                Spacer(minLength: 0)
            }
            .modifier(MessageRowHover(enabled: true, actions: actions))
            .frame(width: 360, height: 60)
            .padding(40))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 440, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        pump()
        let regions = findRegions(host)
        XCTAssertEqual(regions.count, 3, "one row highlight, one row action tracker, and one chip; no inner chip")
        let row = try XCTUnwrap(regions.max(by: { $0.bounds.width < $1.bounds.width }))
        let chip = try XCTUnwrap(regions.min(by: { $0.bounds.width < $1.bounds.width }))
        XCTAssertEqual(row.bounds.width, 360, accuracy: 1)
        let rowRect = row.convert(row.bounds, to: host)
        let chipRect = chip.convert(chip.bounds, to: host)
        XCTAssertEqual(chipRect.maxX, rowRect.maxX, accuracy: 1)
        XCTAssertGreaterThan(chipRect.minX, rowRect.midX, "chip belongs near the row's end, not the short text")
        let hidden = try snapshot(host)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        for region in regions where region.bounds.width > 300 { region.mouseEntered(with: event) }
        pump()
        XCTAssertNotEqual(hidden, try snapshot(host))
    }

    func testEnteringAnotherMessageClosesPreviousChipWithoutAnExitEvent() throws {
        let actions = MessageActions(onReply: {}, onReplyInThread: {}, onReact: { _ in })
        func makeHost() -> NSView {
            NSHostingView(rootView: Text("Message")
                .frame(width: 260, height: 60)
                .modifier(MessageHoverActions(actions: actions, rowLayout: true))
                .padding(20))
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let first = makeHost(), second = makeHost()
        first.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        second.frame = NSRect(x: 0, y: 100, width: 300, height: 100)
        container.addSubview(first)
        container.addSubview(second)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        pump()
        let firstRow = try XCTUnwrap(findRegions(first).max(by: { $0.bounds.width < $1.bounds.width }))
        let secondRow = try XCTUnwrap(findRegions(second).max(by: { $0.bounds.width < $1.bounds.width }))
        let firstChip = try XCTUnwrap(findRegions(first).min(by: { $0.bounds.width < $1.bounds.width }))
        let firstHidden = try snapshot(first), secondHidden = try snapshot(second)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        firstRow.mouseEntered(with: event)
        pump()
        XCTAssertNotEqual(firstHidden, try snapshot(first))
        // Reproduce missing exit events while moving quickly between rows.
        secondRow.mouseEntered(with: event)
        pump()
        XCTAssertEqual(firstHidden, try snapshot(first))
        let secondShown = try snapshot(second)
        XCTAssertNotEqual(secondHidden, secondShown)
        // An invisible chip and a late exit cannot take ownership back.
        firstChip.mouseEntered(with: event)
        firstRow.mouseExited(with: event)
        pump()
        XCTAssertEqual(firstHidden, try snapshot(first))
        XCTAssertEqual(secondShown, try snapshot(second))
        firstRow.mouseEntered(with: event)
        pump()
        XCTAssertNotEqual(firstHidden, try snapshot(first))
        XCTAssertEqual(secondHidden, try snapshot(second))
    }

    private func pump(_ duration: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(duration)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func findRegions(_ view: NSView) -> [MessageHoverRegion.TrackingView] {
        (view as? MessageHoverRegion.TrackingView).map { [$0] } ?? view.subviews.flatMap(findRegions)
    }

    private func snapshot(_ view: NSView) throws -> Data {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
