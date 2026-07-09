import XCTest
@testable import LChatCore

// The composer's runs ↔ markers bridge (RichTextEdit.swift). The hard
// invariant is the round trip: parse(serialize(runs)) == runs for anything the
// editor can produce — a draft must read back exactly as it was styled.
final class RichTextEditTests: XCTestCase {
    private func roundTrips(_ runs: [RichRun], _ note: String = "") {
        XCTAssertEqual(parseRuns(serializeRuns(runs)), runs, note)
    }

    func testPlainTextSerializesVerbatim() {
        XCTAssertEqual(serializeRuns([RichRun("hello world")]), "hello world")
        // Typed markers in a plain run pass through untouched (same as the web
        // composer: what you type is what is sent).
        XCTAssertEqual(serializeRuns([RichRun("a **manual** marker")]), "a **manual** marker")
    }

    func testMarkersPerStyle() {
        XCTAssertEqual(serializeRuns([RichRun("b", bold: true)]), "**b**")
        XCTAssertEqual(serializeRuns([RichRun("i", italic: true)]), "*i*")
        XCTAssertEqual(serializeRuns([RichRun("bi", bold: true, italic: true)]), "***bi***")
        XCTAssertEqual(serializeRuns([RichRun("s", strike: true)]), "~s~")
        XCTAssertEqual(serializeRuns([RichRun("c", code: true)]), "`c`")
    }

    func testItalicSerializesAsAsteriskForMidWordSafety() {
        // `_` needs word boundaries in the grammar; `*` renders anywhere.
        let s = serializeRuns([RichRun("un"), RichRun("believ", italic: true), RichRun("able")])
        XCTAssertEqual(s, "un*believ*able")
        XCTAssertEqual(parseRuns(s), [RichRun("un"), RichRun("believ", italic: true), RichRun("able")])
    }

    func testStyledRunSplitsAtNewlines() {
        // Markers can't span lines, so each line wraps on its own.
        XCTAssertEqual(serializeRuns([RichRun("one\ntwo", bold: true)]), "**one**\n**two**")
        XCTAssertEqual(serializeRuns([RichRun("a\n\nb", italic: true)]), "*a*\n\n*b*")
    }

    func testWhitespaceOnlyStretchesStayUnwrapped() {
        XCTAssertEqual(serializeRuns([RichRun("  ", bold: true)]), "  ")
        XCTAssertEqual(serializeRuns([RichRun("a\n  \nb", bold: true)]), "**a**\n  \n**b**")
    }

    func testInexpressibleCombosResolveByPriority() {
        // code wins outright; strike drops when combined with bold/italic.
        XCTAssertEqual(serializeRuns([RichRun("x", bold: true, code: true)]), "`x`")
        XCTAssertEqual(serializeRuns([RichRun("x", bold: true, strike: true)]), "**x**")
        XCTAssertEqual(serializeRuns([RichRun("x", italic: true, strike: true)]), "*x*")
    }

    func testParseMirrorsTheFeed() {
        XCTAssertEqual(parseRuns("a **b** *i* ***bi*** ~s~ `c`"), [
            RichRun("a "),
            RichRun("b", bold: true),
            RichRun(" "),
            RichRun("i", italic: true),
            RichRun(" "),
            RichRun("bi", bold: true, italic: true),
            RichRun(" "),
            RichRun("s", strike: true),
            RichRun(" "),
            RichRun("c", code: true),
        ])
    }

    func testLinksFlattenToPlainTextAndCoalesce() {
        // The link and its neighbours read back as one plain run — the composer
        // doesn't style links, and their text must survive verbatim.
        XCTAssertEqual(parseRuns("see https://x.com now"), [RichRun("see https://x.com now")])
    }

    func testUnderscoreItalicCanonicalizesToAsterisk() {
        // Not a round trip — parse reads `_i_`, serialize re-emits `*i*`.
        XCTAssertEqual(serializeRuns(parseRuns("_i_")), "*i*")
    }

    func testRoundTripsEverythingTheEditorProduces() {
        roundTrips([RichRun("plain")])
        roundTrips([RichRun("a "), RichRun("b", bold: true), RichRun(" c")])
        roundTrips([RichRun("x", bold: true, italic: true)], "combined bold italic")
        roundTrips([
            RichRun("mixed "),
            RichRun("bold", bold: true),
            RichRun(" and "),
            RichRun("both", bold: true, italic: true),
            RichRun(" then\nplain line two"),
        ])
        roundTrips([RichRun("líne ✨ emoji", italic: true)], "unicode survives")
    }

    func testMultiLineStyledRunsCanonicalizeStably() {
        // A styled run spanning a newline splits per line (markers can't span
        // lines), so its parse is the canonical split form — the newline itself
        // is a plain run, which styles identically in the editor (styling on a
        // newline is invisible). What must hold is stability from then on:
        // serializing the canonical form reproduces the same markers.
        let s = serializeRuns([RichRun("two\nlines", bold: true), RichRun(" tail")])
        XCTAssertEqual(s, "**two**\n**lines** tail")
        let canonical = parseRuns(s)
        XCTAssertEqual(canonical, [
            RichRun("two", bold: true),
            RichRun("\n"),
            RichRun("lines", bold: true),
            RichRun(" tail"),
        ])
        XCTAssertEqual(serializeRuns(canonical), s, "canonical form is a fixed point")
    }
}
