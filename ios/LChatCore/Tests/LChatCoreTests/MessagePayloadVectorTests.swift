import XCTest
@testable import LChatCore

// Drift gate for native message decryption: the fixture blob was encrypted by
// the web crypto (regenerate with `node test/messageblob.test.mjs --emit`) with
// every optional envelope field populated. GroupKey + MessagePayload must open
// it and decode ALL of it — text, sender stamp, ts, attachment dimensions, and
// the reply reference — or the native feed renders garbage where the web doesn't.
final class MessagePayloadVectorTests: XCTestCase {
    struct Vector: Decodable {
        let keyB64: String
        let blob: String
        let expect: Expect
        struct Expect: Decodable {
            let text: String
            let name: String
            let uid: String
            let ts: Int64
            let attachments: [Att]
            let replyTo: Reply
            struct Att: Decodable {
                let id: String; let name: String; let type: String
                let w: Int; let h: Int; let size: Int64
                let poster: String?; let dur: Double?
            }
            struct Reply: Decodable { let id: Int64; let name: String; let snippet: String }
        }
    }

    func testMessageBlobDecodesFully() throws {
        let v = try fixture(Vector.self, "message-payload-vector")
        let raw = try XCTUnwrap(Data(base64urlEncoded: v.keyB64), "fixture key is not valid base64url")
        let key = try GroupKey(rawKey: raw)
        let p = try key.decryptJSON(MessagePayload.self, blob: v.blob)

        XCTAssertEqual(p.text, v.expect.text)
        XCTAssertEqual(p.name, v.expect.name)
        XCTAssertEqual(p.uid, v.expect.uid)
        XCTAssertEqual(p.ts, v.expect.ts)
        XCTAssertNil(p.type, "vector payload is untyped (today's messages)")
        XCTAssertTrue(p.isRenderableChat)

        let atts = try XCTUnwrap(p.attachments, "attachments missing")
        XCTAssertEqual(atts.count, v.expect.attachments.count)
        for (att, expect) in zip(atts, v.expect.attachments) {
            XCTAssertEqual(att.id, expect.id)
            XCTAssertEqual(att.name, expect.name)
            XCTAssertEqual(att.type, expect.type)
            XCTAssertEqual(att.w, expect.w)
            XCTAssertEqual(att.h, expect.h)
            XCTAssertEqual(att.size, expect.size)
            XCTAssertEqual(att.poster, expect.poster)
            XCTAssertEqual(att.dur, expect.dur)
        }
        XCTAssertTrue(atts[0].isImage)
        XCTAssertTrue(atts[1].isVideo)

        let reply = try XCTUnwrap(p.replyTo, "replyTo missing")
        XCTAssertEqual(reply.id, v.expect.replyTo.id)
        XCTAssertEqual(reply.name, v.expect.replyTo.name)
        XCTAssertEqual(reply.snippet, v.expect.replyTo.snippet)
    }
}
