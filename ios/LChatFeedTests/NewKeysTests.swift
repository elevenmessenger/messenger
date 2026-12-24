import SwiftUI
import XCTest

@testable import LChat
@testable import LChatCore

// 🤖 A space that turned this phone away: the real list of spaces, navigation
// and root-view modifier, with the space's answers put in place beforehand.
@MainActor
final class NewKeysTests: XCTestCase {
    private let space = "https://turned-away.invalid"
    private var window: UIWindow!

    override func setUp() async throws { Keychain.testItems = [:] }
    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        Keychain.testItems = nil
    }

    private func held(_ who: String, _ token: String) -> SavedInstance {
        SavedInstance(origin: space, deviceToken: token, screenName: "Sam", userPub: "p-" + who, userPriv: "k-" + who,
                      groupName: "Choir", addedAt: 1)
    }
    private func list(_ who: String, _ token: String) throws -> HomeVault.Contents {
        try JSONDecoder().decode(HomeVault.Contents.self, from: JSONSerialization.data(withJSONObject: [
            "v": 1, "servers": [["url": space, "name": "Choir", "credentials":
                ["token": token, "userPub": "p-" + who, "userPriv": "k-" + who, "name": "Sam"]]],
        ]))
    }
    private func chat(_ id: String) -> ChatThread {
        ChatThread(id: id, kind: "group", title: "Basses", preview: "See you there", lastAt: 1, unread: false, pinned: false,
                   hidden: false, members: [], threadKeyB64: "a2V5")
    }
    /// The phone, on one space, with last session's chats kept on it.
    private func phone(_ inst: SavedInstance) async -> (AppState, NavModel, () -> Int) {
        ThreadListSnapshot.clear(origin: space) // and forget it was ever saved
        ThreadListSnapshot.save(origin: space, name: "Choir", rows: [chat("t1")])
        let app = AppState(), nav = NavModel()
        app.instances = [inst]
        nav.selectInstance(inst, remember: false)
        await nav.store?.hydrate()
        var pulls = 0
        window = UIWindow(frame: .init(x: 0, y: 0, width: 200, height: 200))
        window.rootViewController = UIHostingController(rootView: Color.clear.modifier(
            NewKeys(app: app, nav: nav, push: PushManager(), path: .constant([])) { pulls += 1 }))
        window.isHidden = false
        window.layoutIfNeeded()
        return (app, nav, { pulls })
    }
    private func wait(_ until: () -> Bool) async {
        for _ in 0..<100 where !until() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testTheListsKeyOpensTheSpaceAgainWithItsChatsStillThere() async throws {
        let gone = "t-" + UUID().uuidString, fresh = "t-" + UUID().uuidString
        let (app, nav, pulls) = await phone(held("old", gone))
        app.merge(vault: try list("web", fresh))
        XCTAssertEqual(app.instances.map(\.deviceToken), [gone], "not while it may still work")

        SpaceKeys.refuse(gone)
        NotificationCenter.default.post(name: SpaceKeys.tokenRefused, object: nil)
        await wait { pulls() == 1 }
        XCTAssertEqual(pulls(), 1, "the list is read again at once")

        SpaceKeys.accept(fresh, as: "u-new")
        app.merge(vault: try list("web", fresh))
        await wait { nav.store?.instance.deviceToken == fresh }
        XCTAssertEqual(nav.store?.instance.userPriv, "k-web")
        XCTAssertEqual(nav.store?.myUserId, "u-new")
        XCTAssertEqual(nav.store?.threads.map(\.id), ["t1"], "on screen from the start")
        XCTAssertEqual(InstancesStore.load().map(\.userPriv), ["k-web"])
        XCTAssertEqual(SpaceKeys.load().unsaved(app.instances).map(\.userPriv), ["k-old"], "the old key is kept")

        app.remove(app.instances[0])
        XCTAssertTrue(SpaceKeys.load().unsaved([]).isEmpty, "until the space is removed here")
    }

    /// Removed, and not invited back.
    func testNothingBetterInTheListChangesNothing() async throws {
        let gone = "t-" + UUID().uuidString
        let (app, nav, _) = await phone(held("old", gone))
        SpaceKeys.refuse(gone)
        let (before, store) = (app.instances, nav.store)
        app.merge(vault: try list("old", gone))
        let dead = "t-" + UUID().uuidString
        SpaceKeys.refuse(dead)
        app.merge(vault: try list("web", dead))
        await app.rescueSpaces(from: try list("web", dead).servers, removed: nil).value
        XCTAssertEqual(app.instances, before)
        XCTAssertTrue(nav.store === store)
        XCTAssertEqual(nav.store?.threads.map(\.id), ["t1"])
    }

    /// Removed and invited back: a new member, with chats of their own.
    func testAChatThatIsntTheirsAnyMoreCloses() {
        let open: [Route] = [.chats, .thread("eleven"), .thread("t1")]
        XCTAssertEqual(NavModel.still(open, in: [chat("eleven"), chat("t1")]), open, "the same member keeps their place")
        XCTAssertEqual(NavModel.still(open, in: [chat("eleven"), chat("t2")]), [.chats, .thread("eleven")])
        XCTAssertEqual(NavModel.still(open, in: [chat("t2")]), [.chats])
        XCTAssertEqual(NavModel.still(open, in: []), open, "a list that couldn't be read closes nothing")
    }
}
