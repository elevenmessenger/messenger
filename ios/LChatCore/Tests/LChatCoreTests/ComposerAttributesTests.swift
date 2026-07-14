import XCTest
@testable import LChatCore

// The storage→model adapter (#890 stage 2): synthetic attributed strings in,
// wire bytes out — headless, because .composerStyle is the style truth and
// no UIKit/AppKit is needed to read it.
final class ComposerAttributesTests: XCTestCase {
    private func attr(_ parts: [(String, InlineStyle)]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (text, style) in parts {
            var attrs: [NSAttributedString.Key: Any] = [:]
            if !style.isPlain { attrs[.composerStyle] = ComposerStyleAttr(style) }
            out.append(NSAttributedString(string: text, attributes: attrs))
        }
        return out
    }

    private let bold = InlineStyle(bold: true)

    func testPlainPassesVerbatim() {
        for s in ["hello", "a\nb", "2*3 and ~x~", "", "líne ✨"] {
            XCTAssertEqual(composerMarkdown(of: attr([(s, .plain)])), s)
        }
    }

    func testMarksSerialize() {
        XCTAssertEqual(composerMarkdown(of: attr([("b", bold)])), "**b**")
        XCTAssertEqual(composerMarkdown(of: attr([("i", InlineStyle(italic: true))])), "*i*")
        XCTAssertEqual(composerMarkdown(of: attr([("s", InlineStyle(strike: true))])), "~s~")
        XCTAssertEqual(composerMarkdown(of: attr([("c", InlineStyle(code: true))])), "`c`")
        XCTAssertEqual(
            composerMarkdown(of: attr([("say ", .plain), ("it", InlineStyle(bold: true, italic: true)), ("!", .plain)])),
            "say ***it***!")
    }

    func testTypedNewlineStaysPlain() {
        // The marked-break contract: a typed Shift+Return inserts a PLAIN
        // "\n" — the mark closes and reopens on the wire.
        let a = attr([("a", bold), ("\n", .plain), ("b", bold)])
        XCTAssertEqual(composerMarkdown(of: a), "**a**\n**b**")
    }

    func testStyledNewlineSpansTheMark() {
        // Select-across-lines ⌘B styles the "\n" too — one marked span.
        let a = attr([("a\nb", bold)])
        XCTAssertEqual(composerMarkdown(of: a), "**a\nb**")
    }

    func testAdjacentSameStyleRunsCoalesce() {
        // Rendering-only attribute churn fragments runs; the grammar must not
        // see the seams (an in-mark escape proves the runs merged).
        let a = attr([("a", bold), ("*", bold), ("b", bold)])
        XCTAssertEqual(composerMarkdown(of: a), "**a\\*b**")
    }

    func testDisplayEqualsStorageString() {
        let a = attr([("plain ", .plain), ("bold", bold), ("\n", .plain), ("tail", .plain)])
        XCTAssertEqual(displayText([.paragraph(composerInlineNodes(of: a))]), a.string)
    }

    func testStyleAttrEquality() {
        // Attribute-run coalescing depends on isEqual across separately
        // created instances.
        XCTAssertEqual(ComposerStyleAttr(bold), ComposerStyleAttr(InlineStyle(bold: true)))
        XCTAssertNotEqual(ComposerStyleAttr(bold), ComposerStyleAttr(.plain))
    }
}

// Stage 3: line kinds — storage lines with .composerLineKind derive to blocks.
extension ComposerAttributesTests {
    private func kinded(_ parts: [(String, LineKind)]) -> NSAttributedString {
        // Each part is one line (joined by \n), carrying its kind attribute.
        let out = NSMutableAttributedString()
        for (i, part) in parts.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n", attributes: kindAttrs(parts[i].1))) }
            out.append(NSAttributedString(string: part.0, attributes: kindAttrs(part.1)))
        }
        return out
    }
    private func kindAttrs(_ kind: LineKind) -> [NSAttributedString.Key: Any] {
        kind == .paragraph ? [:] : [.composerLineKind: ComposerLineKindAttr(kind)]
    }

    func testKindlessLinesStayOneParagraph() {
        let a = NSAttributedString(string: "a\nb\n\nc")
        XCTAssertEqual(composerMarkdown(of: a), "a\nb\n\nc") // unchanged from stage 2
    }

    func testBulletLinesSerializeAsAList() {
        let a = kinded([("intro", .paragraph), ("one", .bullet), ("two", .bullet)])
        XCTAssertEqual(composerMarkdown(of: a), "intro\n\n- one\n- two")
    }

    func testOrderedStartFromFirstLine() {
        let a = kinded([("a", .ordered(3)), ("b", .ordered(4))])
        XCTAssertEqual(composerMarkdown(of: a), "3. a\n4. b")
    }

    func testQuoteAndFenceLines() {
        let a = kinded([("q", .quote), ("x = 1", .fence(lang: "js")), ("y = 2", .fence(lang: "js"))])
        XCTAssertEqual(composerMarkdown(of: a), "> q\n\n```js\nx = 1\ny = 2\n```")
    }

    func testStyledRunsInsideAListItem() {
        let bold = InlineStyle(bold: true)
        let line = NSMutableAttributedString(string: "buy ", attributes: [.composerLineKind: ComposerLineKindAttr(.bullet)])
        line.append(NSAttributedString(string: "milk", attributes: [
            .composerLineKind: ComposerLineKindAttr(.bullet),
            .composerStyle: ComposerStyleAttr(bold),
        ]))
        XCTAssertEqual(composerMarkdown(of: line), "- buy **milk**")
    }
}
