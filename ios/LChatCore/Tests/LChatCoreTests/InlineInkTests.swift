import XCTest
import SwiftUI
@testable import LChatCore

// 🤖 The inline-run memo must not outlive the colour it baked in.
//
// Link, @mention and `code` runs are the only ones that carry an explicit
// colour in the built AttributedString — plain runs are colourless and inherit
// the bubble's live .foregroundStyle. So when the appearance flips (or the
// member picks another theme) a memo keyed without the ink replays the OLD
// colour for exactly those runs: body text recolours, the link does not, and a
// light-mode ink lands on a dark bubble at ~1.25:1 contrast.
@MainActor
final class InlineInkTests: XCTestCase {
    private let light = ChatTheme.classic.bubbleThemInk.resolved(.light)
    private let dark = ChatTheme.classic.bubbleThemInk.resolved(.dark)

    private func ctx(_ ink: Color) -> MessageBubble.MDContext {
        MessageBubble.MDContext(fontSize: 15, ink: ink, mine: false, mentions: nil)
    }

    private func colours(_ children: [MDInline], ink: Color) -> [Color?] {
        MessageBubble.inlineText(children, ctx: ctx(ink)).runs.map(\.foregroundColor)
    }

    func testLinkRunFollowsTheSchemesInk() {
        // A distinct href per test so a sibling test's memo entry can't answer.
        let link: [MDInline] = [.link(href: "https://example.com/ink", children: [.text("example.com")])]

        // Light first — this is the entry that used to be replayed in the dark.
        XCTAssertEqual(colours(link, ink: light), [light])
        XCTAssertEqual(colours(link, ink: dark), [dark],
                       "link run replayed the light-mode ink after the appearance flipped")
        // And back, so the memo isn't merely last-write-wins.
        XCTAssertEqual(colours(link, ink: light), [light])
    }

    func testCodeChipTintFollowsTheSchemesInk() {
        let code: [MDInline] = [.code("ink-probe")]
        // A code chip tints its BACKGROUND from the ink, not its foreground.
        let lightChip = MessageBubble.inlineText(code, ctx: ctx(light))
        let darkChip = MessageBubble.inlineText(code, ctx: ctx(dark))
        XCTAssertNotEqual(lightChip.runs.map(\.backgroundColor),
                          darkChip.runs.map(\.backgroundColor),
                          "code chip replayed the other scheme's background tint")
    }

    func testPlainRunsStayColourlessSoTheyInheritLive() {
        let plain: [MDInline] = [.text("no colour baked here")]
        XCTAssertEqual(colours(plain, ink: dark), [nil],
                       "plain runs must inherit the bubble's .foregroundStyle, not bake a colour")
    }
}
