import SwiftUI
import XCTest
@testable import LChatCore

// 🤖 The rich-text memo bakes the bubble's ink into links, code chips and
// mentions, so ink has to be part of its key: a link built for one appearance
// was replayed on the other — a light theme's near-black link on a dark bubble
// (Paul's screenshot, 2026-11-05), with the plain text around it correct
// because plain runs carry no colour.
@MainActor
final class InlineTextMemoTests: XCTestCase {
    private func linkColor(_ ink: Color) -> Color? {
        let ctx = MessageBubble.MDContext(fontSize: 15, ink: ink, mine: false, mentions: nil)
        let text = MessageBubble.inlineText([.link(href: "https://example.invalid/memo", children: [.text("a link")])], ctx: ctx)
        return text.runs.compactMap { $0.foregroundColor }.first
    }

    func testALinkTakesTheInkOfTheBubbleItIsDrawnIn() {
        XCTAssertEqual(linkColor(.black), .black)
        XCTAssertEqual(linkColor(.white), .white, "replayed the other appearance's ink")
        XCTAssertEqual(linkColor(.black), .black, "and back again")
    }
}
