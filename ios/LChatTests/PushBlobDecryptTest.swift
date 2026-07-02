import Foundation

// Standalone gate for the notification extension's decrypt path: a push payload's
// blob (produced by the web crypto — see the fixture generator note in the repo)
// must open with GroupKey exactly as the NSE does it. Run via:
//
//   cd ios && swiftc -parse-as-library LChat/Crypto.swift \
//     LChatTests/PushBlobDecryptTest.swift -o /tmp/pushvec \
//     && /tmp/pushvec LChatTests/push-blob-vector.json
//
// A non-zero exit means the NSE would fall back to the generic banner for every
// push — the wire format drifted from crypto.js.
@main
struct PushBlobDecryptTest {
    struct Vector: Decodable {
        let keyB64: String
        let blob: String
        let expectName: String
        let expectText: String
    }
    struct Payload: Decodable {
        let name: String?
        let text: String?
    }

    static func main() {
        let args = CommandLine.arguments
        let path = args.count > 1 ? args[1] : "LChatTests/push-blob-vector.json"
        guard let data = FileManager.default.contents(atPath: path),
              let v = try? JSONDecoder().decode(Vector.self, from: data) else {
            fail("could not read/parse fixture at \(path)")
        }
        guard let raw = Data(base64urlEncoded: v.keyB64) else {
            fail("fixture key is not valid base64url")
        }
        do {
            let key = try GroupKey(rawKey: raw)
            let payload = try key.decryptJSON(Payload.self, blob: v.blob)
            guard payload.name == v.expectName, payload.text == v.expectText else {
                fail("decrypted mismatch: \(String(describing: payload.name)) / \(String(describing: payload.text))")
            }
        } catch {
            fail("decrypt failed: \(error)")
        }
        print("PushBlobDecryptTest OK")
    }

    static func fail(_ msg: String) -> Never {
        FileHandle.standardError.write(Data(("PushBlobDecryptTest FAIL: " + msg + "\n").utf8))
        exit(1)
    }
}
