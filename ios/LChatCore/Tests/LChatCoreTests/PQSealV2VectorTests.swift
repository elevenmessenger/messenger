import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 PQSealV2 against rastrillo's golden vectors, read from the SOURCE TREE
// (internal/e2ee/testdata/rastrillo-golden-v2.json, which Go's v2_test.go also
// runs and pins by SHA-256), so web, Go and native are held to one file. The
// sign sections and keypair documents belong to parts of rastrillo we don't
// port. SHAKE256 has its own checks at the bottom.
final class PQSealV2VectorTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "internal/e2ee/testdata/rastrillo-golden-v2.json")
    }

    private static let golden: [String: Any] = {
        let data = try! Data(contentsOf: url)
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }()

    private func cases(_ path: String...) throws -> [[String: Any]] {
        var node: Any = Self.golden
        for key in path { node = try XCTUnwrap((node as? [String: Any])?[key], "\(path) missing") }
        let list = try XCTUnwrap(node as? [[String: Any]], "\(path) is not a list")
        XCTAssertFalse(list.isEmpty, "\(path) is empty")
        return list
    }

    private func hex(_ value: Any?) throws -> Data {
        let s = try XCTUnwrap(value as? String)
        var out = Data(capacity: s.count / 2)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(try XCTUnwrap(UInt8(s[i ..< j], radix: 16)))
            i = j
        }
        return out
    }

    private func boxKey(_ name: String) throws -> PQSealV2.BoxKey {
        let c = try XCTUnwrap(try cases("keys", "box").first { $0["name"] as? String == name })
        return try PQSealV2.boxKey(seed: try hex(c["seed"]))
    }

    func testBoxKeysFromSeed() throws {
        for c in try cases("keys", "box") {
            let seed = try hex(c["seed"])
            var stream = SHAKE256(seed)
            let (mlkemSeed, scalar) = PQSealV2.expandSeed { stream.read($0) }
            XCTAssertEqual(mlkemSeed, try hex(c["mlkem_seed"]), "\(c["name"]!)")
            XCTAssertEqual(scalar, try hex(c["p384_scalar"]), "\(c["name"]!)")
            let key = try PQSealV2.boxKey(seed: seed)
            XCTAssertEqual(key.publicKey, try hex(c["public"]), "\(c["name"]!)")
            XCTAssertEqual(try PQSealV2.keyID(key.publicKey), try hex(c["key_id"]), "\(c["name"]!)")
        }
        XCTAssertThrowsError(try PQSealV2.boxKey(seed: Data(count: 31)))
    }

    /// Streams crafted so the first P-384 candidates are out of range: the
    /// twin must read the next 48 bytes, as Go does, never fail.
    func testScalarRejectionReadsOn() throws {
        for c in try cases("scalar_rejection") {
            let stream = try hex(c["stream"])
            var offset = 0
            let (mlkemSeed, scalar) = PQSealV2.expandSeed { n in
                defer { offset += n }
                return stream.subdata(in: offset ..< offset + n)
            }
            let why = c["why"] as? String ?? ""
            XCTAssertEqual(mlkemSeed, try hex(c["mlkem_seed"]), why)
            XCTAssertEqual(scalar, try hex(c["p384_scalar"]), why)
            XCTAssertEqual(offset, 64 + 48 * ((c["rejected"] as? Int ?? 0) + 1), why)
        }
    }

    func testKEMDecapsulation() throws {
        for c in try cases("kem") {
            let name = c["name"] as? String ?? ""
            let key = try PQSealV2.boxKey(seed: try hex(c["seed"]))
            XCTAssertEqual(key.publicKey.dropFirst(2), try hex(c["public"]), name)
            XCTAssertEqual(try PQSealV2.decapsulate(enc: try hex(c["enc"]), key: key), try hex(c["shared_secret"]), name)
            for d in try XCTUnwrap(c["decapsulate"] as? [[String: Any]]) {
                let why = d["why"] as? String ?? ""
                if d["error"] as? Bool == true {
                    XCTAssertThrowsError(try PQSealV2.decapsulate(enc: try hex(d["enc"]), key: key), why)
                } else {
                    XCTAssertEqual(try PQSealV2.decapsulate(enc: try hex(d["enc"]), key: key),
                                   try hex(d["shared_secret"]), why)
                }
            }
        }
    }

    func testPublicKeys() throws {
        for c in try cases("public_keys_accepted") {
            XCTAssertEqual(try PQSealV2.keyID(try hex(c["public"])), try hex(c["key_id"]), "\(c["why"]!)")
        }
        for c in try cases("public_keys_refused") {
            XCTAssertFalse(PQSealV2.isValidPublicKey(try hex(c["public"])), "\(c["why"]!)")
        }
        for c in try cases("seal_refused") {
            XCTAssertThrowsError(try PQSealV2.seal(to: try hex(c["public"]), context: "example/grant/v2",
                                                   plaintext: Data("x".utf8)), "\(c["why"]!)")
        }
    }

    func testContextsRefused() throws {
        let key = try boxKey("box-a")
        for c in try cases("contexts_refused") {
            let context = try XCTUnwrap(c["context"] as? String)
            XCTAssertThrowsError(try PQSealV2.seal(to: key.publicKey, context: context, plaintext: Data())) {
                XCTAssertEqual($0 as? PQSealV2.Failure, .context, "\(c["why"]!)")
            }
            XCTAssertThrowsError(try PQSealV2.open(Data([2, 1]), with: key, context: context)) {
                XCTAssertEqual($0 as? PQSealV2.Failure, .context, "\(c["why"]!)")
            }
        }
    }

    /// Each known-answer envelope opens; our info, AAD and key schedule are the
    /// vector's bytes; a fresh seal opens again (HPKE's sender is randomised).
    func testSealKnownAnswers() throws {
        for c in try cases("seal") {
            let name = c["name"] as? String ?? ""
            let key = try boxKey(try XCTUnwrap(c["recipient"] as? String))
            let context = try XCTUnwrap(c["context"] as? String)
            let aad = try hex(c["aad"]), plaintext = try hex(c["plaintext"]), enc = try hex(c["enc"])
            let info = PQSealV2.info(context: context, recipient: key.publicKey)
            XCTAssertEqual(info, try hex(c["info"]), name)
            XCTAssertEqual(PQSealV2.aeadAAD(enc: enc, aad: aad), try hex(c["aead_aad"]), name)
            XCTAssertEqual(try PQSealV2.decapsulate(enc: enc, key: key), try hex(c["shared_secret"]), name)
            let schedule = PQSealV2.schedule(sharedSecret: try hex(c["shared_secret"]), info: info)
            XCTAssertEqual(schedule.key, try hex(c["key"]), name)
            XCTAssertEqual(schedule.nonce, try hex(c["base_nonce"]), name)
            XCTAssertEqual(try PQSealV2.open(try hex(c["sealed"]), with: key, context: context, aad: aad), plaintext, name)
            let fresh = try PQSealV2.seal(to: key.publicKey, context: context, aad: aad, plaintext: plaintext)
            XCTAssertEqual(fresh.count, PQSealV2.overhead + plaintext.count, name)
            XCTAssertEqual(try PQSealV2.open(fresh, with: key, context: context, aad: aad), plaintext, name)
        }
    }

    func testOpenRefused() throws {
        for c in try cases("open_refused") {
            let why = c["why"] as? String ?? ""
            let want: PQSealV2.Failure = c["error"] as? String == "unsupported" ? .unsupported : .cannotOpen
            XCTAssertThrowsError(try PQSealV2.open(try hex(c["sealed"]), with: try boxKey(try XCTUnwrap(c["recipient"] as? String)),
                                                   context: try XCTUnwrap(c["context"] as? String), aad: try hex(c["aad"]))) {
                XCTAssertEqual($0 as? PQSealV2.Failure, want, why)
            }
        }
    }

    func testLimits() throws {
        let key = try boxKey("box-a")
        XCTAssertThrowsError(try PQSealV2.seal(to: key.publicKey, context: "c", aad: Data(count: (1 << 16) + 1), plaintext: Data())) {
            XCTAssertEqual($0 as? PQSealV2.Failure, .aadTooLong)
        }
        let sealed = try PQSealV2.seal(to: key.publicKey, context: "a", plaintext: Data("x".utf8))
        XCTAssertThrowsError(try PQSealV2.open(sealed, with: key, context: "b")) {
            XCTAssertEqual($0 as? PQSealV2.Failure, .cannotOpen)
        }
        let other = try PQSealV2.newBoxKey()
        XCTAssertThrowsError(try PQSealV2.open(sealed, with: other, context: "a"))
    }

    // MARK: SHAKE256

    func testSHAKE256KnownAnswers() throws {
        var empty = SHAKE256(Data())
        XCTAssertEqual(empty.read(32), try hex("46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f"))
        var abc = SHAKE256(Data("abc".utf8))
        XCTAssertEqual(abc.read(32), try hex("483366601360a8771c6863080cc4114d8db44530f8f1e1ee4f94ea37e78b5739"))
    }

    /// The same sponge with SHA-3's domain byte must be CryptoKit's SHA3-256,
    /// across lengths that cross the 136-byte rate; and reading in pieces must
    /// equal reading at once, across squeeze-block boundaries.
    func testSpongeAgreesWithCryptoKitSHA3() throws {
        for length in [0, 1, 135, 136, 137, 271, 272, 273, 500] {
            let input = Data((0 ..< length).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
            var sponge = SHAKE256(input, domain: 0x06)
            XCTAssertEqual(sponge.read(32), Data(SHA3_256.hash(data: input)), "length \(length)")
        }
        var whole = SHAKE256(Data("split".utf8)), pieces = SHAKE256(Data("split".utf8))
        let all = whole.read(400)
        var joined = Data()
        for n in [1, 135, 1, 136, 127] { joined += pieces.read(n) }
        XCTAssertEqual(all, joined)
    }
}
