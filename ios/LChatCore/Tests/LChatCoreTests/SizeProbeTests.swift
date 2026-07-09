import XCTest
import SwiftUI
@testable import LChatCore

// 🤖 The typing bubble must be EXACTLY one message line tall at every text
// size (Paul's spec). Measured against a REAL MessageBubble, not a
// reconstruction, so bubble-padding changes can't silently diverge the two.
final class SizeProbeTests: XCTestCase {
    @MainActor
    func testTypingBubbleMatchesOneLineBubbleAtEverySize() {
        let msg = ChatFeedModel.Message(id: 1, name: "James", text: "hello",
                                        mine: false, at: 1_700_000_000, edited: false)
        for size: CGFloat in [11, 13, 15, 17, 20] {
            let typing = ImageRenderer(content:
                TypingBubble(theme: .named("classic")).environment(\.chatFontSize, size))
            let bubble = ImageRenderer(content:
                MessageBubble(message: msg, showSender: false, theme: .named("classic"))
                    .environment(\.chatFontSize, size))
            let t = typing.nsImage?.size.height ?? 0
            let b = bubble.nsImage?.size.height ?? 0
            print("PROBE size \(size): typing \(t) bubble \(b)")
            XCTAssertEqual(t, b, accuracy: 1.0,
                           "typing bubble \(t) vs real one-line bubble \(b) at size \(size)")
        }
    }
}
