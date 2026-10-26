import Foundation
import XCTest
@testable import LChatCore

// 🤖 Approval pushes (HomePush; home/approvalpush.go): the registration
// throttle, and that the Mac's local banner says exactly what the relay's
// APNs banner says (read from internal/apns in the source tree, so the two
// can't drift).
final class HomePushTests: XCTestCase {
    func testRegistersOnChangeAndAtMostDaily() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let m = HomePush.marker(sessionToken: "tok-abcdefghij", apnsHex: "aa11")
        XCTAssertEqual(m, "cdefghij|aa11")
        XCTAssertTrue(HomePush.needsRegister(last: nil, marker: m, now: now))
        let fresh: [String: Any] = ["m": m, "at": now.timeIntervalSince1970 - 60]
        XCTAssertFalse(HomePush.needsRegister(last: fresh, marker: m, now: now))
        let stale: [String: Any] = ["m": m, "at": now.timeIntervalSince1970 - HomePush.refreshInterval]
        XCTAssertTrue(HomePush.needsRegister(last: stale, marker: m, now: now))
        // A new sign-in or a new APNs token registers straight away.
        XCTAssertTrue(HomePush.needsRegister(last: fresh, marker: "other|aa11", now: now))
    }

    func testBannerWordsMatchTheRelay() throws {
        let go = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "internal/apns/apns.go")
        let src = try String(contentsOf: go, encoding: .utf8)
        XCTAssertTrue(src.contains("ApprovalTitle = \"\(HomePush.title)\""))
        XCTAssertTrue(src.contains("ApprovalBody  = \"\(HomePush.body)\""))
        for s in [HomePush.title, HomePush.body] {
            XCTAssertFalse(s.lowercased().contains("passkey"))
            XCTAssertFalse(s.lowercased().contains("backup"))
        }
    }
}
