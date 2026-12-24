import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 A space's key replaced in one place, while another device still holds the
// older one. The real push, against a stand-in for home's saved list.
final class ReplacedKeyTests: XCTestCase {
    private let space = "https://a.example", client = HomeClient(base: URL(string: "https://replaced.test")!)
    private let dek = SymmetricKey(size: .bits256)

    override func setUp() { URLProtocol.registerClass(FakeList.self); Keychain.testItems = [:] }
    override func tearDown() { URLProtocol.unregisterClass(FakeList.self); Keychain.testItems = nil }

    private func creds(_ who: String) -> [String: String] {
        ["token": "t-" + who, "userPub": "p-" + who, "userPriv": "k-" + who, "name": "Sam"]
    }
    private func held(_ who: String, addedAt: Double, starred: Bool? = nil) -> SavedInstance {
        SavedInstance(origin: space, deviceToken: "t-" + who, screenName: "Sam", userPub: "p-" + who, userPriv: "k-" + who,
                      groupName: "Choir", starred: starred, addedAt: addedAt)
    }
    private func save(_ who: String) throws {
        FakeList.set(try HomeVault.sealRawObject(
            ["v": 1, "servers": [["url": space, "name": "Choir", "credentials": creds(who)]]], keys: ["x": "x"], dek: dek))
    }
    private func savedKey(after inst: SavedInstance) async throws -> String? {
        let landed = await HomeSync.push(instances: [inst], session: HomeSession(token: "h", credentialID: "x", dek: dek), client: client)
        XCTAssertTrue(landed)
        let obj = try HomeVault.openRawObject(FakeList.bytes, dek: dek)
        XCTAssertEqual((obj["servers"] as? [[String: Any]])?.first?["starred"] as? Bool, inst.starred)
        return try entry()["userPriv"]
    }
    private func entry() throws -> [String: String] {
        let obj = try HomeVault.openRawObject(FakeList.bytes, dek: dek)
        return try XCTUnwrap((obj["servers"] as? [[String: Any]])?.first?["credentials"] as? [String: String])
    }
    /// This device reads the list, as a refresh or a sign-in does.
    private func read() throws {
        let c = try entry()
        let server = HomeVault.Server(url: space, name: "Choir", credentials: .init(
            token: c["token"]!, userPub: c["userPub"]!, userPriv: c["userPriv"]!, name: "Sam"))
        SpaceKeys.update { $0.saw([server]) }
    }

    /// Replaced on the web; then a star on a phone that joined long before.
    func testAStarDoesntPutTheOlderKeyBack() async throws {
        try save("new")
        let key = try await savedKey(after: held("old", addedAt: 1000, starred: true))
        XCTAssertEqual(key, "k-new")
    }

    /// The other way round: joined again on this phone. Must keep working.
    func testJoiningAgainHereSavesTheNewKey() async throws {
        try save("old")
        try read()
        SpaceKeys.update { $0.joined(self.held("new", addedAt: 9000)) }
        try read() // a refresh before the save goes out changes nothing
        let key = try await savedKey(after: held("new", addedAt: 9000))
        XCTAssertEqual(key, "k-new")
        XCTAssertFalse(SpaceKeys.load().isUnsaved(held("new", addedAt: 9000)))
    }

    /// Joined again here AND replaced on the web since. Nobody can say which is
    /// right, so the list keeps its key, and goes on keeping it.
    func testBothChangedKeepsTheSavedKey() async throws {
        try save("old")
        try read()
        SpaceKeys.update { $0.joined(self.held("mine", addedAt: 9000)) }
        try save("web")
        for starred in [true, false] {
            let key = try await savedKey(after: held("mine", addedAt: 9000, starred: starred ? true : nil))
            XCTAssertEqual(key, "k-web")
        }
        XCTAssertTrue(SpaceKeys.load().isUnsaved(held("mine", addedAt: 9000)), "this device's copy is the only one")
    }

    /// A key the list has already held is never a new one, however it comes back.
    func testAnOldSavedKeyIsNeverTakenForAJoin() async throws {
        try save("old")
        try read()
        try save("new")
        try read()
        SpaceKeys.update { $0.joined(self.held("old", addedAt: 9000)) }
        let key = try await savedKey(after: held("old", addedAt: 9000))
        XCTAssertEqual(key, "k-new")
    }

    /// Joining before the list was ever read here: unsure, so the list wins.
    func testJoiningBeforeReadingTheListKeepsTheSavedKey() async throws {
        try save("web")
        SpaceKeys.update { $0.joined(self.held("mine", addedAt: 9000)) }
        let key = try await savedKey(after: held("mine", addedAt: 9000))
        XCTAssertEqual(key, "k-web")
    }

    // ---- the list's copy landing on the Mac ----

    private func landed(_ saved: SavedInstance, on ours: SavedInstance) -> SavedInstance {
        SpaceKeys.load().land(saved, on: ours)
    }

    func testTheMacNeverDropsAKeyItHasntSaved() throws {
        try save("web")
        try read()
        let out = landed(held("web", addedAt: 1, starred: true), on: held("mine", addedAt: 9000))
        XCTAssertEqual([out.userPriv, out.deviceToken], ["k-mine", "t-mine"])
        XCTAssertEqual(out.starred, true, "the star still comes from the list")
    }

    func testTheMacTakesANewerSavedKey() throws {
        try save("old")
        try read()
        try save("new")
        try read()
        var fromList = held("new", addedAt: 1)
        fromList.myUserId = "whoever-held-the-old-key" // as the Mac fills it in
        let out = landed(fromList, on: held("old", addedAt: 1))
        XCTAssertEqual(out.myUserId, "")
        XCTAssertEqual([out.userPriv, out.deviceToken], ["k-new", "t-new"])
    }

    func testTheMacKeepsItsOwnTokenUntilItsTurnedAway() async throws {
        let token = "t-mac-" + UUID().uuidString // refusals last for the run
        var mac = held("same", addedAt: 1)
        mac.deviceToken = token
        try save("same")
        try read()
        XCTAssertEqual(landed(held("same", addedAt: 1), on: mac).deviceToken, token)
        SpaceKeys.refuse(token)
        XCTAssertEqual(landed(held("same", addedAt: 1), on: mac), mac, "not before the space takes the list's")
        SpaceKeys.accept("t-same", as: "u1")
        XCTAssertEqual(landed(held("same", addedAt: 1), on: mac).deviceToken, "t-same")
        // Nor does a token that no longer works go over the list's.
        _ = try await savedKey(after: mac)
        XCTAssertEqual(try entry()["token"], "t-same")
    }


    /// Removed, invited again, and joined on the web. This Mac still has the old
    /// key, has only just updated, and has never read the list by these rules.
    func testARefusedMacTakesTheListsNewKeyAndSetsItsOwnAside() throws {
        var mac = held("old", addedAt: 1)
        mac.deviceToken = "t-gone-" + UUID().uuidString
        try save("web")
        try read()
        XCTAssertEqual(landed(held("web", addedAt: 1), on: mac).userPriv, "k-old", "not while it may still work")
        SpaceKeys.refuse(mac.deviceToken)
        XCTAssertEqual(landed(held("web", addedAt: 1), on: mac), mac, "not before the space takes the list's")
        SpaceKeys.accept("t-web", as: "u2")
        let out = landed(held("web", addedAt: 1), on: mac)
        XCTAssertEqual([out.userPriv, out.deviceToken, out.myUserId], ["k-web", "t-web", "u2"])
        // The old key is kept, once however often that happens, and counts as unsaved.
        _ = landed(held("web", addedAt: 1), on: mac)
        XCTAssertEqual(SpaceKeys.load().unsaved([out]).map(\.userPriv), ["k-old"])
        // …until the list has it, or the space is removed from this Mac.
        var keys = SpaceKeys.load()
        keys.forgetSetAside(at: space)
        XCTAssertTrue(keys.unsaved([out]).isEmpty)
        keys = SpaceKeys.load()
        keys.saw("p-old", at: space)
        XCTAssertTrue(keys.unsaved([out]).isEmpty)
    }

    // ---- a space that turned this device away (iPhone and Mac) ----

    private func listed(_ who: String, token: String) -> HomeVault.Server {
        .init(url: space, name: "Choir", credentials: .init(token: token, userPub: "p-" + who, userPriv: "k-" + who, name: "Sam"))
    }
    private func says(_ status: Int, _ body: String) -> URLSession {
        FakeMe.answer = (status, Data(body.utf8))
        FakeMe.asked = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeMe.self]
        return URLSession(configuration: config)
    }
    private func turnedAway(_ who: String) -> SavedInstance {
        var inst = held(who, addedAt: 1, starred: true)
        (inst.deviceToken, inst.myUserId) = ("t-gone-" + UUID().uuidString, "u-old")
        SpaceKeys.refuse(inst.deviceToken)
        return inst
    }

    func testTheListsKeyIsTakenOnceTheSpaceAcceptsIt() async {
        let phone = turnedAway("old"), other = held("other", addedAt: 1), token = "t-" + UUID().uuidString
        let list = [listed("web", token: token)]
        let found = await SpaceKeys.check(list, for: [phone], session: says(200, #"{"user_id":"u-new"}"#))
        XCTAssertTrue(found)
        var next = phone
        (next.deviceToken, next.userPub, next.userPriv, next.myUserId) = (token, "p-web", "k-web", "u-new")
        XCTAssertEqual(SpaceKeys.load().rescued([other, phone], from: list), [other, next], "only that space, and its star stays")
        XCTAssertEqual(SpaceKeys.load().unsaved([next]).map(\.userPriv), ["k-web", "k-old"], "the old key is kept")
    }

    /// Signed out from elsewhere: the same person, so nothing is set aside.
    func testTheSameKeyTakesOnlyTheListsToken() async {
        let phone = turnedAway("same"), token = "t-" + UUID().uuidString
        let list = [listed("same", token: token)]
        _ = await SpaceKeys.check(list, for: [phone], session: says(200, #"{"user_id":"u-old"}"#))
        var next = phone
        next.deviceToken = token
        XCTAssertEqual(SpaceKeys.load().rescued([phone], from: list), [next])
        XCTAssertNil(SpaceKeys.load().spaces[space]?.setAside)
    }

    /// Removed, and not invited back: whatever the list has, nothing changes.
    func testNothingBetterInTheListChangesNothing() async {
        let phone = turnedAway("old")
        for (list, status, body) in [
            ([listed("old", token: phone.deviceToken)], 403, #"{"error":"not a member"}"#), // the very same copy
            ([listed("old", token: "t-" + UUID().uuidString)], 403, #"{"error":"not a member"}"#),
            ([listed("web", token: "t-" + UUID().uuidString)], 403, #"{"error":"not a member"}"#),
            ([listed("web", token: "t-" + UUID().uuidString)], 502, "<html>"), // the space didn't say
            ([listed("web", token: "t-" + UUID().uuidString)], 200, #"{"device_count":0}"#),
            ([], 200, #"{"user_id":"u"}"#),
        ] {
            let found = await SpaceKeys.check(list, for: [phone], session: says(status, body))
            XCTAssertFalse(found)
            XCTAssertEqual(SpaceKeys.load().rescued([phone], from: list), [phone])
            var copy = held("web", addedAt: 1, starred: true)
            copy.deviceToken = list.first?.credentials?.token ?? "t-none"
            XCTAssertEqual(landed(copy, on: phone), phone, "nor on the Mac")
        }
        XCTAssertNil(SpaceKeys.load().spaces[space]?.setAside)
    }

    /// A phone whose own token may still work isn't touched, or even asked about.
    func testAPhoneThatWasntTurnedAwayKeepsItsKey() async {
        let phone = held("old", addedAt: 1), list = [listed("web", token: "t-" + UUID().uuidString)]
        let found = await SpaceKeys.check(list, for: [phone], session: says(200, #"{"user_id":"u"}"#))
        XCTAssertFalse(found)
        XCTAssertEqual(FakeMe.asked, [])
        XCTAssertEqual(SpaceKeys.load().rescued([phone], from: list), [phone])
    }

    /// A chat kept in memory was built with the old token, and can't use the new.
    @MainActor func testAKeptChatIsBuiltAgainForANewToken() throws {
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64urlEncodedString()
        let thread = ChatThread(id: "t1", kind: "self", title: "Eleven", preview: "", lastAt: 0, unread: false, pinned: false,
                                hidden: false, members: [], threadKeyB64: key, avatar: nil, isApp: true, appId: "welcome")
        var inst = held("same", addedAt: 1)
        inst.origin = "https://kept.invalid"
        let feed = NativeFeedModelCache.shared.model(for: inst, thread: thread, myUserId: "u")
        XCTAssertTrue(feed === NativeFeedModelCache.shared.model(for: inst, thread: thread, myUserId: "u"))
        let talk = try XCTUnwrap(ElevenConversationCache.shared.model(for: inst, thread: thread, myUserId: "u"))
        inst.deviceToken = "t-another"
        XCTAssertFalse(feed === NativeFeedModelCache.shared.model(for: inst, thread: thread, myUserId: "u"))
        XCTAssertFalse(talk === ElevenConversationCache.shared.model(for: inst, thread: thread, myUserId: "u"))
        NativeFeedModelCache.shared.model(for: inst, thread: thread, myUserId: "u").stop()
    }

    /// Only the space itself can say a token is dead.
    func testA403CountsOnlyWhenTheSpaceSaysSo() async {
        let edge = "<html>403 Forbidden</html>", other = #"{"error":"forbidden"}"#, gone = #"{"error":"not a member"}"#
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeMe.self]
        for (status, body, dead) in [(403, edge, false), (403, other, false), (200, gone, false), (500, gone, false),
                                     (200, #"{"user_id":"u"}"#, false), (403, gone, true)] {
            FakeMe.answer = (status, Data(body.utf8))
            let token = "t-me-" + UUID().uuidString
            let told = expectation(forNotification: SpaceKeys.tokenRefused, object: nil)
            told.isInverted = !dead
            await SpaceKeys.ask(URL(string: space)!, about: token, session: URLSession(configuration: config))
            await fulfillment(of: [told], timeout: dead ? 2 : 0.05)
            XCTAssertEqual(SpaceKeys.isRefused(token), dead, "\(status) \(body)")
        }
    }
}

private final class FakeList: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var list = Data()
    nonisolated(unsafe) private static var version = 1
    static var bytes: Data { lock.withLock { list } }
    static func set(_ b: Data) { lock.withLock { list = b; version += 1 } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "replaced.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var sent = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&chunk, maxLength: chunk.count), n > 0 { sent.append(contentsOf: chunk[..<n]) }
            stream.close()
        }
        if request.httpMethod == "PUT" {
            let current = Self.lock.withLock { "\"\(Self.version)\"" }
            guard request.value(forHTTPHeaderField: "If-Match") == current else { return reply(409, Data()) }
            Self.set(sent)
            return reply(200, Data("{\"version\":\"\(Self.lock.withLock { Self.version })\"}".utf8))
        }
        reply(200, Self.bytes)
    }
    private func reply(_ status: Int, _ body: Data) {
        let etag = "\"\(Self.lock.withLock { Self.version })\""
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: ["ETag": etag])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class FakeMe: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer = (200, Data())
    nonisolated(unsafe) static var asked: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.url?.path, "/api/me")
        Self.asked.append(request.url?.query ?? "")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.answer.0, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.answer.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
