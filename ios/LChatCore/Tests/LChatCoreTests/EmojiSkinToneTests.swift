import XCTest
@testable import LChatCore

final class EmojiSkinToneTests: XCTestCase {
    func testAllTonesAndDefault() {
        XCTAssertEqual(EmojiSkinTone.allCases.map { $0.applying(to: "👍") },
                       ["👍", "👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"])
        XCTAssertEqual(EmojiSkinTone.standard.applying(to: "👋🏾"), "👋🏾")
    }

    func testSupportedSequencesAndExplicitChoices() {
        XCTAssertEqual(EmojiSkinTone.medium.applying(to: "Hi 👋 ☝️ 👩‍💻"), "Hi 👋🏽 ☝🏽 👩🏽‍💻")
        XCTAssertEqual(EmojiSkinTone.dark.applying(to: "👍🏻 👩🏾‍💻"), "👍🏻 👩🏾‍💻")
        XCTAssertEqual(EmojiSkinTone.dark.applying(to: "❤️ 😂 🎉 🇮🇪 1️⃣ 👨‍👩‍👧"), "❤️ 😂 🎉 🇮🇪 1️⃣ 👨‍👩‍👧")
        let toned = EmojiSkinTone.mediumLight.applying(to: "🙋‍♀️")
        XCTAssertEqual(toned, "🙋🏼‍♀️")
        XCTAssertEqual(EmojiSkinTone.mediumLight.applying(to: toned), toned)
    }

    func testSuggestionsAndShortcodes() {
        XCTAssertEqual(emojiMatches("+1", skinTone: .dark).first?.emoji, "👍🏿")
        XCTAssertEqual(emojify(":wave: :+1: :tada: :unknown: 👍🏻", skinTone: .medium),
                       "👋🏽 👍🏽 🎉 :unknown: 👍🏻")
        XCTAssertEqual(emojify("typed 👍 and pasted 👋🏿", skinTone: .dark), "typed 👍 and pasted 👋🏿")
    }

    func testTonedReactionsKeepTheirBase() {
        for tone in EmojiSkinTone.allCases {
            XCTAssertEqual(EmojiSkinTone.reactionBase(tone.applying(to: "👍")), "👍")
        }
        XCTAssertEqual(EmojiSkinTone.reactionBase("❤️"), "❤️")
    }
}
