import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 A space that turned this Mac away, over the real app state: the open
// space's store and connection start over with the list's key, or nothing moves.
@MainActor
final class TurnedAwayTests: XCTestCase {
    private let space = "https://turned-away.invalid"

    override func setUp() async throws { Keychain.testItems = [:] }
    override func tearDown() async throws { Keychain.testItems = nil }

    private func list(_ token: String) -> [HomeVault.Server] {
        [.init(url: space, name: "Choir", credentials: .init(token: token, userPub: "p-web", userPriv: "k-web", name: "Sam"))]
    }

    func testTheOpenSpaceStartsOverWithTheListsKeyOrNotAtAll() async throws {
        let gone = "t-" + UUID().uuidString, dead = "t-" + UUID().uuidString, works = "t-" + UUID().uuidString
        let app = MacAppState()
        app.rekey([SavedInstance(origin: space, deviceToken: gone, screenName: "Sam", userPub: "p-old", userPriv: "k-old",
                                 groupName: "Choir", addedAt: 1)])
        let before = app.instances, live = app.spaceLives.live(for: before[0])

        SpaceKeys.refuse(gone)
        SpaceKeys.refuse(dead)
        await app.rescueSpaces(from: list(dead), removed: nil).value
        XCTAssertEqual(app.instances, before, "removed and not invited back")
        XCTAssertTrue(app.spaceLives.live(for: app.instances[0]) === live)

        SpaceKeys.accept(works, as: "u-new")
        SpaceKeys.update { $0.saw(.init(servers: self.list(works))) } // as reading the list does
        await app.rescueSpaces(from: list(works), removed: nil).value
        let next = app.spaceLives.live(for: app.instances[0])
        XCTAssertFalse(next === live)
        XCTAssertEqual([next.store.instance.userPriv, next.store.instance.deviceToken, next.store.myUserId], ["k-web", works, "u-new"])
        XCTAssertEqual(InstancesStore.load(), app.instances)
        XCTAssertEqual(SpaceKeys.load().unsaved(app.instances).map(\.userPriv), ["k-old"], "the old key is kept")
    }
}
