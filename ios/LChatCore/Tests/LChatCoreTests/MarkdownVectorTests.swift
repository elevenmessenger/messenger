import XCTest
@testable import LChatCore

// The markdown rendering contract (issue #531): every vector in
// Fixtures/markdown-vector.json — a byte-identical copy of the canonical
// test/event-vectors/markdown.json, gated by test/markdown.test.mjs — must
// normalize to the same semantic tree on both twins. The web side asserts
// parseMessage(input) == tree; this suite asserts markdownTree(input) == tree.
// When a vector fails here, the twins have diverged: fix MarkdownTree.swift
// (or markdown.js), never the vector.
final class MarkdownVectorTests: XCTestCase {
    struct VectorFile: Decodable {
        let vectors: [Vector]
    }
    struct Vector: Decodable {
        let name: String
        let input: String
        let tree: [MDBlock]
        let plain: String? // pins markdownPlainText (previews/notifications) when present
        let note: String?
    }

    private func loadVectors() throws -> [Vector] {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/markdown-vector", withExtension: "json"),
            "Fixtures/markdown-vector.json missing — run  cp test/event-vectors/markdown.json ios/LChatCore/Tests/LChatCoreTests/Fixtures/markdown-vector.json")
        return try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: url)).vectors
    }

    private func json(_ blocks: [MDBlock]) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? String(decoding: enc.encode(blocks), as: UTF8.self)) ?? "<encode failed>"
    }

    func testVectorCoverage() throws {
        let vectors = try loadVectors()
        XCTAssertGreaterThanOrEqual(vectors.count, 60, "vector corpus shrank — regenerate from web")
    }

    func testAllVectors() throws {
        for v in try loadVectors() {
            let got = markdownTree(v.input)
            XCTAssertEqual(
                got, v.tree,
                """
                vector '\(v.name)' diverged\(v.note.map { " (\($0))" } ?? "")
                input:    \(v.input.debugDescription)
                expected: \(json(v.tree))
                got:      \(json(got))
                """)
            if let plain = v.plain {
                XCTAssertEqual(markdownPlainText(v.input), plain,
                               "vector '\(v.name)' plain projection diverged from the web twin")
            }
        }
    }

    // Beyond the shared corpus: edges the web suite pins in test/markdown.test.mjs.
    func testHostileSchemesNeverLink() {
        let tree = markdownTree("[a](data:text/html,x) [b](vbscript:x) <ftp://x.com>")
        func assertNoLinks(_ inlines: [MDInline]) {
            for node in inlines {
                switch node {
                case .link(let href, _):
                    XCTAssertTrue(href.lowercased().hasPrefix("http"), "non-http(s) link leaked: \(href)")
                case .strong(let c), .em(let c), .strike(let c):
                    assertNoLinks(c)
                default: break
                }
            }
        }
        for block in tree {
            if case .p(let children) = block { assertNoLinks(children) }
        }
    }

    func testMismatchedTildesStayLiteral() {
        XCTAssertEqual(markdownTree("~a~~"), [.p([.text("~a~~")])])
    }

    func testAdjacentTextMerges() {
        XCTAssertEqual(markdownTree("a \\* b &amp; c"), [.p([.text("a * b & c")])])
    }

    func testEmptyInput() {
        XCTAssertEqual(markdownTree(""), [])
        XCTAssertEqual(markdownTree("   "), [])
    }
}
