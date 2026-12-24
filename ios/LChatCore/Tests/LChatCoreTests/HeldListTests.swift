import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 The old list coming back after a fresh start (HeldList.swift): the twin of
// home/test/heldlist.test.mjs, against a stand-in for home that keeps versions.
final class HeldListTests: XCTestCase {
    private let client = HomeClient(base: URL(string: "https://held-list.test")!)
    private let dek = HomeCrypto.generateDEK()
    private let now = 1_800_000_000_000.0
    private let prf = Data(repeating: 1, count: 32)
    private var mine: [String: SymmetricKey] { ["credMINE": HomeCrypto.kekFromPRF(prf)] }
    private let ways = ["phrase/v1": "p", "device/x": "d"]

    override func setUpWithError() throws {
        FakeHeld.reset()
        URLProtocol.registerClass(FakeHeld.self)
        FakeHeld.bytes = try new([])
        FakeHeld.held = [try old([space("a"), space("b")])]
    }
    override func tearDown() {
        URLProtocol.unregisterClass(FakeHeld.self)
        HeldList.forget()
    }

    private func space(_ name: String, _ token: String = "old") -> [String: Any] {
        ["url": "https://\(name).test", "name": name, "credentials": ["token": token, "userPub": "", "userPriv": "k" + token], "newer": 7]
    }
    /// A space that is only an address on the list: added, but not set up yet.
    private func stub(_ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["url": "https://\(name).test", "setup": "https://\(name).test/join/setup#x", "setupAt": 1].merging(more) { $1 }
    }
    private func same(_ a: [[String: Any]], _ b: [[String: Any]], _ why: String = "", line: UInt = #line) {
        XCTAssertEqual(a as NSArray, b as NSArray, why, line: line)
    }
    private func new(_ servers: [[String: Any]], removed: [String] = [], keys: [String: String]? = nil,
                     dek: SymmetricKey? = nil, daysAgo: Double = 1) throws -> Data {
        var obj: [String: Any] = ["v": 1, "servers": servers, "fresh": ["at": now - daysAgo * 86_400_000]]
        if !removed.isEmpty { obj["removed"] = removed.map { ["url": "https://\($0).test", "ts": 5] } }
        return try HomeVault.sealRawObject(obj, keys: keys ?? ways, dek: dek ?? self.dek)
    }
    private func old(_ servers: [[String: Any]]) throws -> Data {
        let its = HomeCrypto.generateDEK()
        return try HomeVault.sealRawObject(["v": 1, "servers": servers],
                                           keys: ["credMINE": try HomeCrypto.wrapDEK(its, kek: HomeCrypto.kekFromPRF(prf))], dek: its)
    }
    private func run(_ keks: [String: SymmetricKey]? = nil, dek: SymmetricKey? = nil,
                     wanted: () -> Bool = { true }) async throws -> HeldList.Result {
        try await HeldList.bringBack(keks ?? mine, session: HomeSession(token: "t", credentialID: "", dek: dek ?? self.dek),
                                     client: client, now: now, wanted: wanted)
    }
    /// name:token of each space on the saved list.
    private func listed() throws -> [String] {
        try HomeVault.open(FakeHeld.bytes!, dek: dek).servers.map { "\($0.name ?? ""):\($0.credentials?.token ?? "")" }
    }

    func testASavedKeyThatOpensTheOldListBringsItsSpacesBack() async throws {
        let r = try await run()
        XCTAssertEqual(r.added, 2)
        XCTAssertEqual(r.contents?.servers.map(\.url), ["https://a.test", "https://b.test"], "for this device")
        XCTAssertEqual(try listed(), ["a:old", "b:old"])
        XCTAssertEqual(try HomeCrypto.unpack(FakeHeld.bytes!).keys, ways, "every way into the new list is as it was")
        let obj = try HomeVault.openRawObject(FakeHeld.bytes!, dek: dek)
        XCTAssertNotNil(obj["fresh"])
        XCTAssertEqual((obj["servers"] as? [[String: Any]])?.first?["newer"] as? Int, 7, "what this app doesn't know rides along")
    }

    func testNothingComesBackWithAnotherKeyOrAnotherAccounts() async throws {
        let was = FakeHeld.bytes
        for keks in [["credMINE": HomeCrypto.kekFromPRF(Data(repeating: 2, count: 32))], ["credTHEIRS": HomeCrypto.kekFromPRF(prf)]] {
            let r = try await run(keks)
            XCTAssertEqual(r.added, 0)
        }
        XCTAssertEqual(FakeHeld.bytes, was)
        XCTAssertEqual(FakeHeld.writes, 0)
    }

    func testWhatsOnTheNewListWinsAndARemovedSpaceStaysRemoved() async throws {
        FakeHeld.bytes = try new([space("a", "new")], removed: ["b"])
        FakeHeld.held = [try old([space("a"), space("b"), space("c")])]
        let r = try await run()
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(try listed(), ["a:new", "c:old"])
    }

    func testASaveFromSomewhereElseMeanwhileIsKept() async throws {
        FakeHeld.saveFirst = try new([space("joined", "new"), space("a", "new")], keys: ways.merging(["credNEW": "w"]) { a, _ in a })
        let r = try await run()
        XCTAssertEqual(r.added, 1)
        XCTAssertEqual(try listed(), ["joined:new", "a:new", "b:old"])
        XCTAssertEqual(try HomeCrypto.unpack(FakeHeld.bytes!).keys["credNEW"], "w")
    }

    func testAListThatNeverStopsChangingOrWontOpenIsLeftAlone() async throws {
        let was = FakeHeld.bytes
        FakeHeld.alwaysConflict = true
        do { _ = try await run(); XCTFail("said it saved") } catch {}
        FakeHeld.alwaysConflict = false
        do { _ = try await run(dek: HomeCrypto.generateDEK()); XCTFail("it can't open that") } catch {}
        let left = try await run(wanted: { false })
        XCTAssertEqual(left.added, 0, "signed out meanwhile")
        XCTAssertEqual(FakeHeld.bytes, was)
        XCTAssertEqual(FakeHeld.writes, 0)
    }

    func testAfterThirtyDaysHomeIsntAsked() async throws {
        FakeHeld.bytes = try new([], daysAgo: 30)
        let r = try await run()
        XCTAssertEqual(r.added, 0)
        XCTAssertFalse(FakeHeld.asked, "gone")
        FakeHeld.bytes = try new([], daysAgo: 29.9)
        let still = try await run()
        XCTAssertEqual(still.added, 2)
    }

    func testAnAccountThatNeverStartedFreshIsntAskedAbout() async throws {
        FakeHeld.bytes = try HomeVault.sealRawObject(["v": 1, "servers": [space("x")]], keys: ways, dek: dek)
        let r = try await run()
        XCTAssertEqual(r.added, 0)
        XCTAssertFalse(FakeHeld.asked)
    }

    func testStartedFreshTwiceTheNewerOldListHasTheLastWord() {
        let spaces = HeldList.spaces(in: [
            ["servers": [space("a", "newer")], "removed": [["url": "https://b.test", "ts": 1]]],
            ["servers": [space("a"), space("b"), space("c"), [:]]], [:],
        ])
        XCTAssertEqual(spaces.compactMap { $0["name"] as? String }, ["a", "c"])
        XCTAssertEqual((spaces.first?["credentials"] as? [String: Any])?["token"] as? String, "newer")
    }

    // An entry without a key never stands in the way of one that has it. Home
    // deletes the old list, so a key skipped here is lost (savedmerge.js).
    func testABareAddressOnTheNewListGetsTheOldListsKey() async throws {
        FakeHeld.bytes = try new([stub("a", ["starred": true]), space("mine", "new")])
        let r = try await run()
        XCTAssertEqual(r.added, 2, "the one filled in counts, and so does the one put back")
        same(try HomeVault.openRawObject(FakeHeld.bytes!, dek: dek)["servers"] as! [[String: Any]],
             [space("a").merging(["starred": true]) { $1 }, space("mine", "new"), space("b")])
        XCTAssertEqual(r.contents?.servers.first?.credentials?.userPriv, "kold", "for this device")
    }

    func testFillingInOneSpaceIsEnoughToSaveAndOnlyOnce() async throws {
        FakeHeld.bytes = try new([stub("a")])
        FakeHeld.held = [try old([space("a")])]
        let first = try await run(), second = try await run()
        XCTAssertEqual([first.added, second.added], [1, 0])
        XCTAssertEqual(FakeHeld.writes, 1)
    }

    func testOnlyTheKeyComesFromTheOldList() {
        let starred: [String: Any] = ["starred": true]
        let (obj, added) = HeldList.merge(
            [space("c").merging(["name": "Old c", "starred": true]) { $1 }, space("a").merging(starred) { $1 }, space("b").merging(starred) { $1 }],
            into: ["servers": [stub("b", ["name": "Bee", "archived": true]), stub("a", ["name": "a.test"]), space("c", "new")]])
        XCTAssertEqual(added, 2)
        same(obj["servers"] as! [[String: Any]],
             [space("b").merging(["name": "Bee", "archived": true]) { $1 }, space("a"), space("c", "new")],
             "name, star, archive and order stay, and the setup links are done with")
    }

    func testABareAddressThatNothingHasAKeyForIsLeftAsItIs() {
        let noPriv = space("a").merging(["credentials": ["token": "t", "userPriv": ""]]) { $1 }
        for theirs in [stub("a", ["name": "Old"]), noPriv, ["url": "https://a.test"]] {
            let (obj, added) = HeldList.merge([theirs], into: ["servers": [stub("a")]])
            XCTAssertEqual(added, 0)
            same(obj["servers"] as! [[String: Any]], [stub("a")])
        }
    }

    func testStartedFreshTwiceANewerBareAddressDoesntHideAnOlderKey() {
        same(HeldList.spaces(in: [
            ["servers": [stub("a", ["name": "Ay", "archived": true]), stub("b"), space("c", "newer")]],
            ["servers": [stub("a"), space("b"), space("c")]],
            ["servers": [space("a").merging(["starred": true]) { $1 }, space("b", "oldest")]],
        ]), [space("a").merging(["name": "Ay", "archived": true]) { $1 }, space("b"), space("c", "newer")])
    }

    func testAKeyFromBeforeASpaceWasRemovedIsntUsedAgain() {
        let gone: [[String: Any]] = [["url": "https://a.test", "ts": 1]]
        same(HeldList.spaces(in: [["servers": [stub("a")]], ["servers": [], "removed": gone], ["servers": [space("a")]]]), [stub("a")])
        XCTAssertEqual(HeldList.merge([space("a")], into: ["servers": [], "removed": gone]).added, 0)
    }

    func testAKeyIsKeptInMemoryUntilSignOut() throws {
        _ = try HomeVault.openWithPasskey(try new([]), credentialID: "credMINE", prf: prf)
        XCTAssertEqual(Array(HeldList.kept.keys), ["credMINE"])
        LockedOut.sessionStored(nil)
        XCTAssertTrue(HeldList.kept.isEmpty)
        HeldList.keep("credX", prf: Data())
        XCTAssertTrue(HeldList.kept.isEmpty, "it can't unlock")
    }
}

/// home's /api/blob and /api/blob/held for one account.
private final class FakeHeld: URLProtocol {
    nonisolated(unsafe) static var bytes: Data?
    nonisolated(unsafe) static var held: [Data] = []
    nonisolated(unsafe) static var version = 4
    nonisolated(unsafe) static var writes = 0
    nonisolated(unsafe) static var asked = false
    /// Another device saves this just before our first write lands.
    nonisolated(unsafe) static var saveFirst: Data?
    nonisolated(unsafe) static var alwaysConflict = false
    static func reset() { (bytes, held, version, writes, asked, saveFirst, alwaysConflict) = (nil, [], 4, 0, false, nil, false) }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "held-list.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let (status, body) = answer()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: ["ETag": "\"\(Self.version)\""])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func answer() -> (Int, Data) {
        if request.url!.path == "/api/blob/held" {
            Self.asked = true
            let rows = Self.held.map { #"{"id":"1-a","blob":"\#($0.base64urlEncodedString())"}"# }.joined(separator: ",")
            return (200, Data("{\"held\":[\(rows)]}".utf8))
        }
        guard request.httpMethod == "PUT" else { return Self.bytes.map { (200, $0) } ?? (404, Data()) }
        if let theirs = Self.saveFirst {
            (Self.bytes, Self.saveFirst) = (theirs, nil)
            Self.version += 1
        }
        guard !Self.alwaysConflict, request.value(forHTTPHeaderField: "If-Match") == "\"\(Self.version)\"" else { return (409, Data()) }
        Self.bytes = sentBody()
        Self.version += 1
        Self.writes += 1
        return (200, Data(#"{"version":"\#(Self.version)"}"#.utf8))
    }

    private func sentBody() -> Data {
        guard let s = request.httpBodyStream else { return request.httpBody ?? Data() }
        s.open()
        defer { s.close() }
        var out = Data(), buf = [UInt8](repeating: 0, count: 65536)
        while case let n = s.read(&buf, maxLength: buf.count), n > 0 { out.append(contentsOf: buf[0..<n]) }
        return out
    }
}
