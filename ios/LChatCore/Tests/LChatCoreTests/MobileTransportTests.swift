import XCTest
@testable import LChatCore

final class MobileTransportTests: XCTestCase {
    /// Exercises the actual Swift → Objective-C → Go → server → Go → Swift
    /// boundary, rather than bypassing the app adapters with Go-only tests.
    @MainActor
    func testRealServerThroughSharedCore() async throws {
        guard let path = ProcessInfo.processInfo.environment["ELEVEN_MOBILE_FIXTURE"] else {
            throw XCTSkip("Run the synthetic mobile device rig and set ELEVEN_MOBILE_FIXTURE")
        }
        struct Session: Decodable { let base: String; let token: String }
        struct Fixture: Decodable { let session: Session; let thread: String; let key: String }
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let base = try XCTUnwrap(URL(string: f.session.base))
        let api = LChatAPI(baseURL: base, token: f.session.token)
        let key = try GroupKey(base64url: f.key)
        let ready = expectation(description: "Go socket connected")
        let received = expectation(description: "Go socket received Swift ciphertext")
        let socket = try XCTUnwrap(ChatSocket(baseURL: base, token: f.session.token))
        var connected = false
        let text = "iOS shared-core integration " + UUID().uuidString
        socket.onStatus = { status in if status == "connected" && !connected { connected = true; ready.fulfill() } }
        socket.onFrame = { frame in
            guard frame.type == "msg", frame.thread_id == f.thread, let blob = frame.blob,
                  let payload = try? key.decryptJSON([String: String].self, blob: blob), payload["text"] == text else { return }
            received.fulfill()
        }
        socket.start()
        defer { socket.stop() }
        await fulfillment(of: [ready], timeout: 10)
        XCTAssertTrue(socket.isLive)
        let blob = try key.encryptJSON(["name": "Mobile Tester", "text": text])
        let sent = await api.postMessage(thread: f.thread, blob: blob)
        XCTAssertTrue(sent)
        await fulfillment(of: [received], timeout: 10)
        let history = await api.messages(thread: f.thread, after: 0)
        XCTAssertTrue(history.contains { row in
            (try? key.decryptJSON([String: String].self, blob: row.blob))?["text"] == text
        })
        socket.stop()
        XCTAssertFalse(socket.isLive)
    }
}
