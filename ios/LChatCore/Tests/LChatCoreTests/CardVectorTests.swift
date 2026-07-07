import XCTest
@testable import LChatCore

// 🤖 Card contract tests — the Swift third of test/event-vectors/cards.json
// (web: test/cards.test.mjs; Go: internal/bot/card_test.go). The fixture is a
// byte-identical copy of the canonical file (drift-checked by the web test).
// A failure here means native has drifted from the contract: fix the
// implementation, never the vector, unless the schema is deliberately
// changing on all three platforms in one PR.
final class CardVectorTests: XCTestCase {
    struct VectorFile: Decodable {
        let schema: Int
        let vectors: [Vector]
    }
    struct Vector: Decodable {
        let name: String
        let card: JSONValue?
        let want: JSONValue?
    }

    func loadVectors() throws -> VectorFile {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/cards-vector", withExtension: "json"),
                                "cards-vector.json fixture missing")
        return try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: url))
    }

    func testVectors() throws {
        let file = try loadVectors()
        XCTAssertEqual(file.schema, Card.schema, "vector file schema must match Card.schema")
        for v in file.vectors {
            let got = Card.normalize(v.card)
            if let want = v.want, want != .null {
                guard let got else {
                    XCTFail("\(v.name): normalized to nil, want \(want)")
                    continue
                }
                XCTAssertEqual(got.canonical(), want, v.name)
            } else {
                XCTAssertNil(got, "\(v.name): must fail closed")
            }
        }
    }

    // The payload decode carries a card through and ignores its absence.
    func testPayloadCarriesCard() throws {
        let json = #"{"name":"Dawn","text":"fallback","card":{"schema":1,"blocks":[{"b":"text","text":"hi"}]}}"#
        let p = try JSONDecoder().decode(MessagePayload.self, from: Data(json.utf8))
        let card = Card.normalize(p.card)
        XCTAssertEqual(card?.blocks, [.text("hi")])

        let plain = try JSONDecoder().decode(MessagePayload.self, from: Data(#"{"name":"A","text":"x"}"#.utf8))
        XCTAssertNil(plain.card)
        XCTAssertNil(Card.normalize(plain.card))
    }

    // Normalize is idempotent through the canonical form.
    func testIdempotent() throws {
        let file = try loadVectors()
        for v in file.vectors {
            guard let once = Card.normalize(v.card) else { continue }
            XCTAssertEqual(Card.normalize(once.canonical()), once, v.name)
        }
    }
}
