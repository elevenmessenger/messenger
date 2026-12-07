import XCTest
@testable import LChatCore

// 🤖 Sign-out only wipes what the account already holds (review P0-4).
final class SignOutGuardTests: XCTestCase {
    func testWipesOnlyAfterASaveThatLanded() {
        XCTAssertTrue(SignOutGuard.safeToWipe(after: .landed, hasSpaces: true))
        XCTAssertTrue(SignOutGuard.safeToWipe(after: .nothingToWrite, hasSpaces: true))
        XCTAssertFalse(SignOutGuard.safeToWipe(after: .failed, hasSpaces: true))
        XCTAssertFalse(SignOutGuard.safeToWipe(after: .locked, hasSpaces: true))
        XCTAssertFalse(SignOutGuard.safeToWipe(after: .signedOut, hasSpaces: true))
    }

    func testNothingToLoseWithNoSpaces() {
        XCTAssertTrue(SignOutGuard.safeToWipe(after: .failed, hasSpaces: false))
        XCTAssertTrue(SignOutGuard.safeToWipe(after: .locked, hasSpaces: false))
    }

    func testMessageSaysWhyAndWhatIsLost() {
        let locked = SignOutGuard.unsavedMessage(after: .locked, device: "iPhone")
        XCTAssertTrue(locked.contains("locked on this iPhone"))
        XCTAssertTrue(locked.contains("can't be brought back"))
        XCTAssertTrue(SignOutGuard.unsavedMessage(after: .failed, device: "Mac").contains("offline"))
        for s in [locked, SignOutGuard.unsavedTitle] {
            XCTAssertFalse(s.contains("—"), "no em dashes in UI copy")
        }
    }
}
