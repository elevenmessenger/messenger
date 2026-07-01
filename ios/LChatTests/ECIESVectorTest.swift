import Foundation

// Standalone gate for the native ECIES unwrap. Compiles the real Crypto.swift and
// asserts it unwraps the committed cross-implementation fixture (produced by the web
// crypto in test/threadkey.test.mjs) to the expected thread key. Run via:
//
//   cd ios && swiftc -parse-as-library LChat/Crypto.swift \
//     LChatTests/ECIESVectorTest.swift -o /tmp/eciesvec \
//     && /tmp/eciesvec LChatTests/thread-key-vector.json
//
// A non-zero exit means the native ECIES has drifted from the web's wire format.
@main
struct ECIESVectorTest {
    struct Vector: Decodable {
        let privPkcs8B64: String
        let pubRawB64: String
        let wrappedB64: String
        let expectedThreadKeyB64: String
    }

    static func main() {
        let args = CommandLine.arguments
        let path = args.count > 1 ? args[1] : "LChatTests/thread-key-vector.json"
        guard let data = FileManager.default.contents(atPath: path),
              let v = try? JSONDecoder().decode(Vector.self, from: data) else {
            fail("could not read/parse fixture at \(path)")
        }
        guard let expected = Data(base64urlEncoded: v.expectedThreadKeyB64) else {
            fail("fixture expectedThreadKeyB64 is not valid base64url")
        }
        do {
            let got = try ECIES.unwrap(wrappedB64: v.wrappedB64, privPkcs8B64: v.privPkcs8B64)
            guard got == expected else {
                fail("unwrapped key != expected\n  got:      \(got.base64urlEncodedString())\n  expected: \(v.expectedThreadKeyB64)")
            }
            // Wrap round-trip: wrap a known key to the fixture's public key, then
            // unwrap with its private key. Validates ECIES.wrap (used when starting a
            // chat) produces a blob the unwrap path — and thus the web — can open.
            let fresh = try ECIES.wrap(rawKey: expected, recipientPubB64: v.pubRawB64)
            let back = try ECIES.unwrap(wrappedB64: fresh, privPkcs8B64: v.privPkcs8B64)
            guard back == expected else { fail("wrap→unwrap round-trip mismatch") }
            print("ECIESVectorTest OK")
        } catch {
            fail("ECIES.unwrap threw: \(error)")
        }
    }

    static func fail(_ msg: String) -> Never {
        FileHandle.standardError.write(Data("FAIL: \(msg)\n".utf8))
        exit(1)
    }
}
