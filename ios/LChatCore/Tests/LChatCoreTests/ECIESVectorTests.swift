import XCTest
@testable import LChatCore

// Drift gate for the native ECIES wrap/unwrap: asserts Crypto.swift opens the
// committed cross-implementation fixture (produced by the web crypto — regenerate
// with `node test/threadkey.test.mjs --emit`). A failure means the native ECIES
// has drifted from the web's wire format.
final class ECIESVectorTests: XCTestCase {
    struct Vector: Decodable {
        let privPkcs8B64: String
        let pubRawB64: String
        let wrappedB64: String
        let expectedThreadKeyB64: String
    }

    func testUnwrapMatchesWebVector() throws {
        let v = try fixture(Vector.self, "thread-key-vector")
        let expected = try XCTUnwrap(Data(base64urlEncoded: v.expectedThreadKeyB64),
                                     "fixture expectedThreadKeyB64 is not valid base64url")
        let got = try ECIES.unwrap(wrappedB64: v.wrappedB64, privPkcs8B64: v.privPkcs8B64)
        XCTAssertEqual(got, expected, "unwrapped key != expected — native ECIES drifted from crypto.js")

        // Wrap round-trip: wrap a known key to the fixture's public key, then
        // unwrap with its private key. Validates ECIES.wrap (used when starting a
        // chat) produces a blob the unwrap path — and thus the web — can open.
        let fresh = try ECIES.wrap(rawKey: expected, recipientPubB64: v.pubRawB64)
        let back = try ECIES.unwrap(wrappedB64: fresh, privPkcs8B64: v.privPkcs8B64)
        XCTAssertEqual(back, expected, "wrap→unwrap round-trip mismatch")
    }
}

// Decode a JSON fixture bundled with the test target.
func fixture<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json"),
                            "missing fixture \(name).json")
    return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
}
