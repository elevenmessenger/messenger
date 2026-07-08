import XCTest
import SwiftUI
@testable import LChatCore

// 🤖 The typing bubble must be EXACTLY one message line tall at every text
// size (Paul's spec) — it derives its height from an invisible one-line text
// with a real bubble's font + insets, and this pins the two together.
final class SizeProbeTests: XCTestCase {
    @MainActor
    func testTypingBubbleMatchesOneLineBubbleAtEverySize() {
        for size: CGFloat in [11, 13, 15, 17, 20] {
            let typing = ImageRenderer(content:
                TypingBubble(theme: .named("classic")).environment(\.chatFontSize, size))
            // A one-line text bubble's vertical metrics (MessageBubble: the
            // paragraph font + the 9pt vertical insets).
            let bubble = ImageRenderer(content:
                Text("hello").font(.system(size: size)).lineSpacing(2)
                    .padding(EdgeInsets(top: 9, leading: 13, bottom: 9, trailing: 13)))
            let t = typing.nsImage?.size.height ?? 0
            let b = bubble.nsImage?.size.height ?? 0
            XCTAssertEqual(t, b, accuracy: 1.0,
                           "typing bubble \(t) vs one-line bubble \(b) at size \(size)")
        }
    }
}
