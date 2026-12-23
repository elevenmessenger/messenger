import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 The approving device's inbox (ApprovalInbox) against a stand-in for
// home/approvals.go: putting the screen away is not an answer, and must not
// stop the app noticing the next request. The rules of the exchange itself
// are in ApprovalFlowTests.
@MainActor
final class ApprovalInboxTests: XCTestCase {
    override func setUp() async throws {
        FakeRelay.reset()
        URLProtocol.registerClass(FakeRelay.self)
    }
    override func tearDown() async throws { URLProtocol.unregisterClass(FakeRelay.self) }

    private func inbox() -> ApprovalInbox {
        ApprovalInbox(client: HomeClient(base: URL(string: "https://approvals.test")!),
                      approver: { "token" }, watchEvery: .milliseconds(20))
    }

    private func until(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<200 where !ok() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ok(), what)
    }

    /// The screen came up by itself and is showing the first request's code.
    private func comparing() async throws -> ApprovalInbox {
        let inbox = inbox()
        FakeRelay.ask("one")
        await inbox.checkInbox()
        XCTAssertTrue(inbox.showing, "a new request brings the screen up")
        await inbox.review()
        try await until("the code is up") { inbox.state.phase == .comparing }
        return inbox
    }

    func testClosedWithACodeUpItStillNoticesTheNextRequest() async throws {
        let inbox = try await comparing()
        inbox.close()
        XCTAssertTrue(inbox.hasRequest, "closing is not an answer: the menu still leads back to it")
        XCTAssertEqual(inbox.state.phase, .comparing)

        FakeRelay.end("one") // withdrawn, or its ten minutes ran out
        try await until("nothing is asking any more") { !inbox.hasRequest }
        XCTAssertFalse(inbox.showing, "a request that ended by itself brings nothing up")

        FakeRelay.ask("two")
        await inbox.checkInbox()
        XCTAssertEqual(inbox.pending?.id, "two")
        XCTAssertTrue(inbox.showing, "the next request brings the screen up")
    }

    func testAnOpenScreenStillSaysTheRequestIsGone() async throws {
        let inbox = try await comparing()
        FakeRelay.end("one")
        try await until("it says so") { inbox.state.phase == .expired }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(inbox.state.phase, .expired, "and keeps saying it until it's closed")
        XCTAssertTrue(inbox.showing)
        inbox.close()
        XCTAssertFalse(inbox.hasRequest)
    }

    func testClosedAndReopenedItIsTheSameCode() async throws {
        let inbox = try await comparing()
        let code = inbox.state.code
        inbox.close()
        try await Task.sleep(for: .milliseconds(100))
        inbox.showing = true
        XCTAssertEqual(inbox.state.phase, .comparing)
        XCTAssertEqual(inbox.state.code, code)
    }
}

/// home/approvals.go for one approver: the waiting list, and a new device that
/// answers as soon as this one joins. An ended request is a 404.
private final class FakeRelay: URLProtocol, @unchecked Sendable {
    private struct Request { let pub: Data, nonce: Data; var joined = false }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String: Request] = [:]

    static func reset() { lock.withLock { requests = [:] } }
    static func ask(_ id: String) {
        lock.withLock {
            requests[id] = Request(pub: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
                                   nonce: ApprovalRequester.random32())
        }
    }
    static func end(_ id: String) { _ = lock.withLock { requests.removeValue(forKey: id) } }

    private static func answer(_ method: String, _ path: [String]) -> (Int, [String: Any]) {
        lock.withLock {
            guard let id = path.first else {
                return (200, ["approvals": requests.filter { !$0.value.joined }.map { id, r in
                    ["id": id, "state": "waiting", "created": 1,
                     "commit": HomeApproval.commit(pubN: r.pub, nonceN: r.nonce).base64urlEncodedString()] as [String: Any]
                }])
            }
            guard let r = requests[id] else { return (404, [:]) }
            if path.last == "contribute" { requests[id]?.joined = true; return (200, [:]) }
            if method == "DELETE" { requests[id] = nil; return (200, [:]) }
            return (200, ["state": "revealed", "label": "", "pub_n": r.pub.base64urlEncodedString(),
                          "nonce_n": r.nonce.base64urlEncodedString()])
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "approvals.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.pathComponents.drop { $0 != "approvals" }.dropFirst()
        let (status, body) = Self.answer(request.httpMethod ?? "GET", Array(path))
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
