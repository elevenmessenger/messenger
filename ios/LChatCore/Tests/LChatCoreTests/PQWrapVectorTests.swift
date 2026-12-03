import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 The hybrid (P-256 + ML-KEM-1024) key-wrap contract, read from the SOURCE
// TREE — internal/e2ee/testdata/pq-vectors.json, generated from crypto.js
// (test/gen-pq-vectors.mjs) and also run by the web (test/pqwrap.test.mjs) and
// Go (internal/e2ee/hybrid_test.go) suites, so there's no copied fixture to
// drift. See docs/pq-key-wrap.md.
final class PQWrapVectorTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "internal/e2ee/testdata/pq-vectors.json")
    }

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func cases(_ key: String) throws -> [[String: String]] {
        let raw = try XCTUnwrap(try vectors()[key] as? [[String: Any]], "\(key) missing")
        XCTAssertFalse(raw.isEmpty, "\(key) is empty")
        return raw.map { $0.compactMapValues { $0 as? String } }
    }

    /// CryptoKit's seed form must be noble's (web) and crypto/mlkem's (Go):
    /// the same 64 bytes derive the same 1568-byte public key.
    func testSeedsDeriveThePinnedPublicKeys() throws {
        for c in try cases("pqKeys") {
            XCTAssertEqual(try PQWrap.publicKey(fromSeedB64: try XCTUnwrap(c["seed"])), c["publicKey"])
        }
    }

    func testWebHybridThreadWrapsOpenNatively() throws {
        for c in try cases("threadWraps") {
            let raw = try ECIES.unwrap(wrappedB64: try XCTUnwrap(c["wrapped"]),
                                       privPkcs8B64: try XCTUnwrap(c["privKey"]),
                                       pqSeedB64: c["pqPriv"])
            XCTAssertEqual(raw.base64urlEncodedString(), c["threadKey"])

            // Reverse direction with the web-generated keys: Swift wraps, Swift opens.
            let rewrapped = try PQWrap.wrap(rawKey: raw, recipientPubB64: try XCTUnwrap(c["pubKey"]),
                                            recipientPQPubB64: try XCTUnwrap(c["pqPub"]))
            XCTAssertEqual(Data(base64urlEncoded: rewrapped)?.first, 0x02)
            XCTAssertEqual(try ECIES.unwrap(wrappedB64: rewrapped, privPkcs8B64: try XCTUnwrap(c["privKey"]),
                                            pqSeedB64: c["pqPriv"]), raw)

            // Without the ML-KEM key the hybrid blob refuses with a named reason.
            XCTAssertThrowsError(try ECIES.unwrap(wrappedB64: try XCTUnwrap(c["wrapped"]),
                                                  privPkcs8B64: try XCTUnwrap(c["privKey"]))) { err in
                guard case PQWrap.Failure.noPQKey = err else { return XCTFail("got \(err)") }
            }
        }
    }

    func testWebHybridSealsOpenNatively() throws {
        let raw = try XCTUnwrap(try vectors()["seals"] as? [[String: Any]])
        for c in raw {
            let pt = try ECIES.open(sealedB64: try XCTUnwrap(c["sealed"] as? String),
                                    privPkcs8B64: try XCTUnwrap(c["privKey"] as? String),
                                    pqSeedB64: c["pqPriv"] as? String)
            let got = try JSONSerialization.jsonObject(with: pt) as? NSDictionary
            XCTAssertEqual(got, c["plaintext"] as? NSDictionary)
        }
    }

    func testClassicStillOpensAndTamperFails() throws {
        let user = ECIES.generateUserKeypair()
        let pq = try PQWrap.generateKeypair()
        let key = ECIES.randomAESKey()

        let classic = try ECIES.wrap(rawKey: key, recipientPubB64: user.pub)
        XCTAssertEqual(try ECIES.unwrap(wrappedB64: classic, privPkcs8B64: user.priv, pqSeedB64: pq.seed), key)

        let hybrid = try PQWrap.wrap(rawKey: key, recipientPubB64: user.pub, recipientPQPubB64: pq.pub)
        let buf = try XCTUnwrap(Data(base64urlEncoded: hybrid))
        XCTAssertEqual(buf.count, PQWrap.headerLen + 12 + 32 + 16)
        for at in [40, 500, PQWrap.headerLen - 1, buf.count - 1] {
            var bad = buf
            bad[at] ^= 1
            XCTAssertThrowsError(try ECIES.unwrap(wrappedB64: bad.base64urlEncodedString(),
                                                  privPkcs8B64: user.priv, pqSeedB64: pq.seed), "byte \(at)")
        }
        let other = try PQWrap.generateKeypair()
        XCTAssertThrowsError(try ECIES.unwrap(wrappedB64: hybrid, privPkcs8B64: user.priv, pqSeedB64: other.seed))
    }
}
