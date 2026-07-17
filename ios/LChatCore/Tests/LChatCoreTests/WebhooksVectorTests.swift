import XCTest
@testable import LChatCore

// 🤖 Incoming-webhook events (issue #610, docs/webhooks.md): the hooks sidecar
// posts typed `webhooks.<ns>` payloads into ordinary threads. Native claims
// none of them — MessagePayload.isRenderableChat is the gate that keeps
// unclaimed typed events out of the feed and out of notifications, exactly as
// the web's foldEvent/isAppType gate does (test/event-vectors/webhooks.json is
// the twin of this fixture; keep the payloads in step). These vectors pin two
// things: the payload DECODES tolerantly (the unknown hook/req envelope never
// fails MessagePayload), and it stays non-renderable.
final class WebhooksVectorTests: XCTestCase {
    func testWebhookEventsDecodeAndStayNonRenderable() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/webhooks-vector", withExtension: "json"),
            "missing fixture webhooks-vector.json")
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let vectors = try XCTUnwrap(raw?["vectors"] as? [[String: Any]], "fixture has no vectors")
        XCTAssertFalse(vectors.isEmpty)

        for vector in vectors {
            let name = vector["name"] as? String ?? "?"
            let event = try XCTUnwrap(vector["event"] as? [String: Any], "\(name): no event")
            let data = try JSONSerialization.data(withJSONObject: event)
            // Tolerant decode: the hook/req envelope is unknown to native and
            // must be ignored, never a decode failure.
            let p = try JSONDecoder().decode(MessagePayload.self, from: data)

            XCTAssertEqual(p.type, event["type"] as? String, "\(name): type must round-trip")
            XCTAssertEqual(p.name, event["name"] as? String, "\(name): attribution name")
            XCTAssertEqual(p.uid, event["uid"] as? String, "\(name): attribution uid")
            // The contract: an unclaimed typed event renders nothing — no
            // bubble, no notification. A future consumer surface may claim a
            // webhooks.* type deliberately; flipping this assertion then must
            // be a conscious cross-platform change with the web's gate.
            XCTAssertFalse(p.isRenderableChat, "\(name): webhook events must not render as chat")
            XCTAssertFalse(p.isReactionEvent, "\(name): webhook events are not reactions")
        }
    }
}
