import XCTest
@testable import LChatCore

// Parity gate for RichText.swift against web/static/format.js — the SAME cases
// as test/format.test.mjs, so a message formats identically in both feeds. If
// one of these fails after a format.js change, update RichText.swift in the
// same change (and vice versa).
final class RichTextTests: XCTestCase {
    private func links(_ s: String) -> [String] {
        richTokens(s).compactMap { if case .link(_, let url) = $0 { return url.absoluteString } else { return nil } }
    }

    func testPlainTextPassesThrough() {
        XCTAssertEqual(richTokens("just a normal message"), [.text("just a normal message")])
    }

    func testHttpsLinkSplits() {
        XCTAssertEqual(richTokens("see https://example.com/page now"), [
            .text("see "), .link("https://example.com/page", URL(string: "https://example.com/page")!), .text(" now"),
        ])
    }

    func testWwwGetsScheme() {
        XCTAssertEqual(links("go to www.example.com"), ["https://www.example.com"])
    }

    func testTrailingPunctuationStripped() {
        XCTAssertEqual(links("look at https://example.com."), ["https://example.com"])
        XCTAssertEqual(links("(https://example.com)"), ["https://example.com"])
    }

    func testJavascriptSchemeIsNotALink() {
        XCTAssertEqual(links("javascript:alert(1)"), [])
    }

    func testMultipleLinks() {
        XCTAssertEqual(links("a https://one.com b http://two.com c"),
                       ["https://one.com", "http://two.com"])
    }

    func testBareDomainsWithKnownTLDs() {
        XCTAssertEqual(links("see rte.ie for news"), ["https://rte.ie"])
        XCTAssertEqual(links("on guardian.co.uk today"), ["https://guardian.co.uk"])
        XCTAssertEqual(links("rte.ie/news here"), ["https://rte.ie/news"])
    }

    func testFileNamesAndEmailsAreNotLinks() {
        for s in ["run node.js today", "open index.html now", "see main.go there", "ping paul@rte.ie now"] {
            XCTAssertEqual(links(s), [], s)
        }
    }

    func testInlineFormatting() {
        XCTAssertEqual(richTokens("a **bold** move"), [.text("a "), .bold("bold"), .text(" move")])
        XCTAssertEqual(richTokens("so *italic* here"), [.text("so "), .italic("italic"), .text(" here")])
        XCTAssertEqual(richTokens("it exists _to test_ :-/"), [.text("it exists "), .italic("to test"), .text(" :-/")])
        XCTAssertEqual(richTokens("some `code` inline"), [.text("some "), .code("code"), .text(" inline")])
        XCTAssertEqual(richTokens("well ~nope~ then"), [.text("well "), .strike("nope"), .text(" then")])
    }

    func testUnderscoreItalicsNeedWordBoundaries() {
        // file_names must not italicize (format.js's lookbehind/lookahead).
        XCTAssertEqual(richTokens("see file_name_here"), [.text("see file_name_here")])
    }

    func testLinksAreNeverFormattedInside() {
        // The underscore inside the URL must not become italics.
        XCTAssertEqual(links("https://example.com/a_b_c"), ["https://example.com/a_b_c"])
    }

    func testEmojiOnlyCount() {
        XCTAssertEqual(emojiOnlyCount("👍"), 1)
        XCTAssertEqual(emojiOnlyCount("😀😂"), 2)
        XCTAssertEqual(emojiOnlyCount("🎉🎉🎉"), 3)
        XCTAssertEqual(emojiOnlyCount("👨‍👩‍👧‍👦"), 1, "ZWJ family is one emoji")
        XCTAssertEqual(emojiOnlyCount("👍🏽"), 1, "skin tone is one emoji")
        XCTAssertEqual(emojiOnlyCount("🇬🇧"), 1, "flag is one emoji")
        XCTAssertEqual(emojiOnlyCount("👍 👍"), 2, "whitespace between emoji allowed")
        XCTAssertEqual(emojiOnlyCount("👍👍👍👍"), 0, "more than 3 renders normally")
        XCTAssertEqual(emojiOnlyCount("hi 👍"), 0)
        XCTAssertEqual(emojiOnlyCount("👍 nice"), 0)
        XCTAssertEqual(emojiOnlyCount("plain text"), 0)
        XCTAssertEqual(emojiOnlyCount(""), 0)
    }
}
