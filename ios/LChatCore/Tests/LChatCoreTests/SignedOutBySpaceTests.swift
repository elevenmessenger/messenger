import XCTest
@testable import LChatCore

// 🤖 Who is told that a space has signed them out, and who isn't.
@MainActor
final class SignedOutBySpaceTests: XCTestCase {
    private func inst(_ token: String) -> SavedInstance {
        SavedInstance(origin: "https://choir.example", deviceToken: token, screenName: "Sam", userPub: "p", userPriv: "k", groupName: "Choir")
    }
    private func list(_ token: String, priv: String = "k2") -> [HomeVault.Server] {
        [.init(url: "https://choir.example", name: "Choir", credentials: .init(token: token, userPub: "p2", userPriv: priv, name: "Sam"))]
    }
    private func fresh() -> String { "t-" + UUID().uuidString }
    private func told(_ inst: SavedInstance, _ servers: [HomeVault.Server]) -> Bool {
        let out = SignedOutBySpace()
        out.read(servers, for: [inst])
        return out.contains(inst)
    }

    func testOnlyOnceTheSpaceHasRefusedIt() {
        let t = fresh()
        XCTAssertFalse(told(inst(t), []))
        SpaceKeys.refuse(t)
        XCTAssertTrue(told(inst(t), []))
    }

    func testNotWhileTheListMayHaveAWayBack() {
        let t = fresh(), other = fresh()
        SpaceKeys.refuse(t)
        XCTAssertFalse(told(inst(t), list(other)), "it couldn't be checked, or it works and is being taken")
        SpaceKeys.accept(other, as: "u")
        XCTAssertFalse(told(inst(t), list(other)))
        SpaceKeys.refuse(other)
        XCTAssertTrue(told(inst(t), list(other)))
        XCTAssertTrue(told(inst(t), list(t)), "the list has the same dead one")
        XCTAssertTrue(told(inst(t), list(fresh(), priv: "")), "a saved space with no key")
    }

    func testJoiningAgainIsTheEndOfIt() {
        let t = fresh(), out = SignedOutBySpace()
        SpaceKeys.refuse(t)
        out.read([], for: [inst(t)])
        XCTAssertTrue(out.contains(inst(t)))
        XCTAssertFalse(out.contains(inst(fresh())))
        XCTAssertFalse(out.contains(nil))
    }

    func testTheWordsAreTheApprovedOnes() {
        XCTAssertEqual(SignedOutLine.text, "This space has signed you out. To come back, ask one of its admins for a new invite.")
    }
}
