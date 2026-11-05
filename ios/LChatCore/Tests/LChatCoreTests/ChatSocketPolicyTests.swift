import XCTest
@testable import LChatCore

// 🤖 ChatSocket's pure policy: the reconnect backoff and the failure reason
// that names what went wrong in the perf ledger (docs/native-perf.md).
final class ChatSocketPolicyTests: XCTestCase {
    func testBackoffDoublesFromThreeAndCapsAtSixty() {
        let delays = (1...8).map { ChatSocket.retryDelay(afterFailures: $0) }
        XCTAssertEqual(delays, [3, 6, 12, 24, 48, 60, 60, 60])
        // Defensive: zero/negative counts behave like the first failure.
        XCTAssertEqual(ChatSocket.retryDelay(afterFailures: 0), 3)
    }

    func testFailureReasonPrefersTheHandshakeStatus() {
        let url = URL(string: "wss://example.test/ws")!
        let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)
        XCTAssertEqual(ChatSocket.failureReason(response: notFound, error: URLError(.badServerResponse)), "http 404")
        let revoked = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)
        XCTAssertEqual(ChatSocket.failureReason(response: revoked, error: nil), "http 403")
    }

    func testFailureReasonFallsBackToTheURLErrorCode() {
        let upgraded = HTTPURLResponse(url: URL(string: "wss://example.test/ws")!, statusCode: 101,
                                       httpVersion: nil, headerFields: nil)
        // A live socket (101) that later dropped: the error, not the status.
        XCTAssertEqual(ChatSocket.failureReason(response: upgraded, error: URLError(.networkConnectionLost)),
                       "error -1005")
        XCTAssertEqual(ChatSocket.failureReason(response: nil, error: URLError(.cannotFindHost)), "error -1003")
        XCTAssertEqual(ChatSocket.failureReason(response: nil, error: nil), "closed")
    }

    func testPerfFloorIsPerDetail() {
        // One space failing nonstop must not hide another's reconnects.
        XCTAssertNotEqual(Perf.floorKey("socket.reconnect", "a.example error -1004"),
                          Perf.floorKey("socket.reconnect", "b.example error -1004"))
        XCTAssertEqual(Perf.floorKey("socket.reconnect", nil), "socket.reconnect|")
    }

    func testWakeReconnectsAStartedSocketOnly() {
        // A socket that was never started has no session: a wake leaves it down.
        let socket = ChatSocket(baseURL: URL(string: "https://example.invalid")!, token: "t")!
        var statuses: [String] = []
        socket.onStatus = { statuses.append($0) }
        NotificationCenter.default.post(name: SystemWake.didWake, object: nil)
        XCTAssertFalse(socket.isLive)
        XCTAssertTrue(statuses.isEmpty)
    }
}
