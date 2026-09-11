import AppKit
import SwiftUI
import XCTest
@testable import LChatCore

@MainActor
final class AvatarOriginTests: MacFeedTestCase {
    func testAvatarClickReportsTheControlFrameAfterLayoutChanges() throws {
        var clicked: CGRect?
        let host = NSHostingView(rootView:
            Color.blue.frame(width: 32, height: 32)
                .overlay { AvatarClickTarget(label: "View photo") { clicked = $0 } }
                .padding(.trailing, 110).padding(.bottom, 90)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 900, height: 700),
                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.3)
        let button = try XCTUnwrap(findButton(in: host))
        button.performClick(nil)
        var frame = try XCTUnwrap(clicked)
        XCTAssertEqual(frame.minX, 758, accuracy: 1)
        XCTAssertEqual(frame.minY, 578, accuracy: 1)
        XCTAssertEqual(frame.width, 32, accuracy: 1)
        XCTAssertEqual(frame.height, 32, accuracy: 1)

        w.setContentSize(NSSize(width: 1000, height: 800))
        pump(0.3)
        button.performClick(nil)
        frame = try XCTUnwrap(clicked)
        XCTAssertEqual(frame.minX, 858, accuracy: 1)
        XCTAssertEqual(frame.minY, 678, accuracy: 1)
    }

    private func findButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton { return button }
        return view.subviews.lazy.compactMap { self.findButton(in: $0) }.first
    }
}
