import XCTest
@testable import LChatCore

// Cross-implementation gate for the per-viewer names blob (#577): opens the
// web-sealed fixture (emitted by test/nicknames.test.mjs from crypto.js
// sealForPub) and round-trips a native seal — so the CryptoKit seal/open pair
// can never drift from the web's wire or JSON shape. Runs with `swift test`
// (no simulator), like ECIESVectorTests.
final class NicknamesVectorTests: XCTestCase {
    private struct Vector: Decodable {
        let privPkcs8B64: String
        let pubRawB64: String
        let sealedB64: String
        let expectedNames: [String: NicknameEntry]
    }

    private func vector() throws -> Vector {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/nicknames-vector", withExtension: "json"),
            "fixture missing — regenerate with: node test/nicknames.test.mjs --emit")
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    func testOpensWebSealedBlob() throws {
        let v = try vector()
        let names = try Nicknames.open(blobB64: v.sealedB64, privPkcs8B64: v.privPkcs8B64)
        XCTAssertEqual(names, v.expectedNames)
    }

    func testNativeSealRoundTrips() throws {
        let v = try vector()
        let sealed = try Nicknames.seal(v.expectedNames, recipientPubB64: v.pubRawB64)
        let reopened = try Nicknames.open(blobB64: sealed, privPkcs8B64: v.privPkcs8B64)
        XCTAssertEqual(reopened, v.expectedNames)
    }

    func testWrongKeyCannotOpen() throws {
        let v = try vector()
        let stranger = ECIES.generateUserKeypair()
        XCTAssertThrowsError(try Nicknames.open(blobB64: v.sealedB64, privPkcs8B64: stranger.priv))
    }
}
