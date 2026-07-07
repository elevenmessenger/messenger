import XCTest
@testable import LChatCore

// Drift gate for the BINARY crypto path: attachments (and avatars) travel as
// raw `iv||ct||tag` bytes, opened natively by GroupKey.decryptBytes
// (BlobImageLoader). The fixture blob was produced by the web's encryptBytes
// (regenerate with `node test/blobbytes.test.mjs --emit`); a failure means
// photos decrypt on one platform and not the other.
final class AttachmentBytesVectorTests: XCTestCase {
    struct Vector: Decodable {
        let keyB64: String
        let blobB64url: String
        let plaintextB64url: String
    }

    func testAttachmentBytesRoundTrip() throws {
        let v = try fixture(Vector.self, "attachment-bytes-vector")
        let raw = try XCTUnwrap(Data(base64urlEncoded: v.keyB64))
        let blob = try XCTUnwrap(Data(base64urlEncoded: v.blobB64url))
        let expected = try XCTUnwrap(Data(base64urlEncoded: v.plaintextB64url))
        let key = try GroupKey(rawKey: raw)

        XCTAssertEqual(try key.decryptBytes(blob), expected,
                       "web-encrypted bytes must open natively")

        // And the reverse: natively-encrypted bytes must be self-consistent
        // (the same combined layout), so a native upload would open on the web.
        let fresh = try key.encryptBytes(expected)
        XCTAssertEqual(try key.decryptBytes(fresh), expected, "native encryptBytes round-trips")
    }
}
