import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 "I don't have another device" and Start fresh (StartFresh.swift): the same
// rules as the web's home/test/lockedout.test.mjs, plus the write itself
// against a stand-in for home/startfresh.go.
final class StartFreshTests: XCTestCase {
    private let dev = "device/AAAAAAAAAAAAAAAAAAAAAA"
    private let home = HomeClient(base: URL(string: "https://start-fresh.test")!)

    override func setUp() {
        FakeHome.reset()
        URLProtocol.registerClass(FakeHome.self)
    }
    override func tearDown() { URLProtocol.unregisterClass(FakeHome.self) }

    private func device(checks: [SymmetricKey] = []) -> HomeDeviceKey {
        let priv = P256.KeyAgreement.PrivateKey()
        return HomeDeviceKey.fixture(id: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64urlEncodedString(),
                                     privPkcs8B64: priv.derRepresentation.base64urlEncodedString(),
                                     pub: priv.publicKey.x963Representation.base64urlEncodedString(),
                                     label: "Eleven on iPhone", checks: checks.map(HomeDeviceKey.dekCheck))
    }
    private func phraseKeys() throws -> Phrase.Keys { try Phrase.keys(fromSeed: Data(repeating: 7, count: 32)) }

    // ---- what is offered ---------------------------------------------------------

    func testStartFreshIsOfferedOnlyWhenNothingElseOpensTheList() {
        func ways(_ keys: [String], _ anchors: [(String, String)]) -> LockedOut.Ways {
            LockedOut.waysBack(keys: Dictionary(uniqueKeysWithValues: keys.map { ($0, "w") }),
                               anchors: anchors.map { .init(kind: $0.0, id: $0.1) })
        }
        XCTAssertEqual(ways([dev], [("siwa", "a")]), .init(device: true, fresh: true))
        XCTAssertEqual(ways([dev, "phrase/v1"], [("phrase", "phrase")]), .init(phrase: true, device: true, lost: true))
        XCTAssertEqual(ways([dev, "phrase/v1", "credA"], [("phrase", "phrase"), ("passkey", "credA")]),
                       .init(phrase: true, passkey: true, device: true), "a lost phrase, but the saved key still opens it")
        XCTAssertEqual(ways([dev, "credA"], [("passkey", "credA")]), .init(passkey: true, device: true))
        XCTAssertEqual(ways([dev, "credA"], [("siwa", "a")]), .init(device: true, fresh: true), "a removed passkey opens nothing")
        XCTAssertEqual(ways([dev, "phrase/v1"], [("siwa", "a")]), .init(device: true, fresh: true), "half a phrase opens nothing")
        XCTAssertEqual(ways([dev, "newkind/x"], []), .init(device: true), "a newer app's key might open it")
    }

    func testStartFreshIsOfferedOnceEveryKeyWasTriedHereAndNotBefore() {
        func ways(_ keys: [String], phrase: Bool = false, tried: Set<String>) -> LockedOut.Ways {
            LockedOut.waysBack(keys: Dictionary(uniqueKeysWithValues: keys.map { ($0, "w") }),
                               anchors: [.init(kind: "passkey", id: "credA"), .init(kind: "passkey", id: "credB")]
                                   + (phrase ? [.init(kind: "phrase", id: "phrase")] : []), tried: tried)
        }
        XCTAssertFalse(ways([dev, "credA", "credB"], tried: ["credA"]).fresh, "the other one might")
        XCTAssertEqual(ways([dev, "credA", "credB"], tried: ["credA", "credB"]),
                       .init(passkey: true, device: true, fresh: true, tried: true), "the key stays in the list too")
        XCTAssertEqual(ways([dev, "credA", "phrase/v1"], phrase: true, tried: ["credA"]),
                       .init(phrase: true, passkey: true, device: true, lost: true, tried: true), "a phrase still opens it, unless it's lost")
        XCTAssertFalse(ways([dev, "credA", "newkind/x"], tried: ["credA"]).fresh)
    }

    func testAReadThatFailedNeverOffersStartFresh() {
        XCTAssertEqual(LockedOut.waysBack(keys: nil, anchors: []), .init())
        XCTAssertEqual(LockedOut.waysBack(keys: [dev: "w"], anchors: nil), .init())
    }

    func testTheApproverCardIsForSpacesWithoutAnAccount() {
        XCTAssertTrue(LockedOut.approverCardDue(hasSpaces: true, signedIn: false, snoozed: false))
        XCTAssertFalse(LockedOut.approverCardDue(hasSpaces: false, signedIn: false, snoozed: false))
        XCTAssertFalse(LockedOut.approverCardDue(hasSpaces: true, signedIn: true, snoozed: false))
        XCTAssertFalse(LockedOut.approverCardDue(hasSpaces: true, signedIn: false, snoozed: true))
    }

    // ---- the new list --------------------------------------------------------------

    func testTheNewListOpensWithThePhraseAndThisDevice() throws {
        let dek = HomeCrypto.generateDEK(), mine = device(checks: [dek]), phrase = try phraseKeys()
        let bytes = try HomeSync.freshVault(instances: [], dek: dek, phrase: phrase, tag: "K7QX", device: mine, now: 5000)
        XCTAssertEqual(Set(try HomeCrypto.unpack(bytes).keys.keys), ["phrase/v1", mine.entryName])
        XCTAssertNotNil(Phrase.open(bytes, keys: phrase))
        XCTAssertNotNil(HomeSync.unlockWithDevice(bytes, device: mine))
        let obj = try HomeVault.openRawObject(bytes, dek: dek)
        XCTAssertEqual((obj["fresh"] as? [String: Any])?["at"] as? Double, 5000, "lockedout.js freshAt")
        XCTAssertEqual((obj["servers"] as? [Any])?.count, 0)
        XCTAssertEqual(Phrase.accountTag(of: obj), "K7QX")
    }

    func testADeviceThatCantKeepAKeyStillGetsThePhrase() throws {
        let bytes = try HomeSync.freshVault(instances: [], dek: HomeCrypto.generateDEK(), phrase: try phraseKeys(),
                                            tag: "", device: nil, now: 1)
        XCTAssertEqual(Array(try HomeCrypto.unpack(bytes).keys.keys), ["phrase/v1"])
    }

    // ---- the write -------------------------------------------------------------------

    private func start() async throws -> SymmetricKey {
        try await HomeSync.replaceWithFresh(try phraseKeys(), tag: "K7QX", proof: "p", token: "t",
                                            instances: [], device: device(), client: home)
    }

    func testItReplacesTheNewestLockedList() async throws {
        FakeHome.conflicts = 1 // saved by another device between the read and the write
        let dek = try await start()
        XCTAssertEqual(FakeHome.writes.map(\.path), ["/api/phrase/fresh", "/api/phrase/fresh"])
        XCTAssertEqual(FakeHome.writes.map(\.ifMatch), ["4", "5"])
        let saved = try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(FakeHome.writes.last?.blob)))
        XCTAssertNoThrow(try HomeVault.openRawObject(saved, dek: dek))
    }

    func testAnAccountWithNoListIsLeftAlone() async throws {
        FakeHome.version = nil
        do { _ = try await start(); XCTFail("nothing was locked") } catch {
            XCTAssertEqual(error as? StartFreshError, .failed)
        }
        XCTAssertTrue(FakeHome.writes.isEmpty)
    }

    func testRefusalsSayWhatToDo() async throws {
        func outcome(_ status: Int, _ body: String) async -> Error? {
            FakeHome.refusal = (status, body)
            do { _ = try await start(); return nil } catch { return error }
        }
        var e = await outcome(401, "confirm it's you first")
        XCTAssertEqual(e as? PhraseError, .confirm, "back to the confirm step")
        e = await outcome(409, "phrase already in use")
        XCTAssertEqual(e as? StartFreshError, .taken)
        e = await outcome(500, "db error")
        XCTAssertEqual(e as? StartFreshError, .failed)
        for id in ["fresh.taken", "fresh.failed"] { XCTAssertNotNil(LockoutCopy.strings[id]) }
    }

    // ---- the old devices ---------------------------------------------------------------

    func testADeviceWithTheOldKeyIsLockedNotEmpty() throws {
        let old = HomeCrypto.generateDEK(), new = HomeCrypto.generateDEK()
        let mine = device(checks: [old])
        let bytes = try HomeSync.freshVault(instances: [], dek: new, phrase: try phraseKeys(), tag: "",
                                            device: device(), now: 1)
        guard case .locked = HomeSync.newKey(bytes, device: mine) else { return XCTFail("expected locked") }
        // Its own wrap, under a key it was given properly, just opens.
        let known = device(checks: [new])
        let wrapped = try HomeSync.freshVault(instances: [], dek: new, phrase: try phraseKeys(), tag: "",
                                              device: known, now: 1)
        guard case .opens = HomeSync.newKey(wrapped, device: known) else { return XCTFail("expected it to open") }
    }

    func testRubbishFromHomeNeverCostsThisDeviceItsKey() {
        guard case .unreadable = HomeSync.newKey(Data("<html>".utf8), device: nil) else {
            return XCTFail("not a list, so nothing to conclude")
        }
    }
}

/// home, as far as Start fresh sees it.
private final class FakeHome: URLProtocol {
    struct Write { let path: String; let ifMatch: String; let blob: String }
    nonisolated(unsafe) static var version: Int?
    nonisolated(unsafe) static var conflicts = 0
    nonisolated(unsafe) static var refusal: (Int, String)?
    nonisolated(unsafe) static var writes: [Write] = []
    static func reset() { (version, conflicts, refusal, writes) = (4, 0, nil, []) }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "start-fresh.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let (status, body, headers) = answer()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func answer() -> (Int, String, [String: String]) {
        let path = request.url!.path
        switch path {
        case "/api/blob":
            guard let v = Self.version else { return (404, "no blob", [:]) }
            return (200, "locked", ["ETag": "\"\(v)\""])
        case "/api/phrase/begin":
            return (200, #"{"session":"s","challenge":"\#(Data(repeating: 1, count: 32).base64urlEncodedString())"}"#, [:])
        default:
            if let (status, text) = Self.refusal { return (status, text, [:]) }
            let sent = (try? JSONSerialization.jsonObject(with: sentBody())) as? [String: String] ?? [:]
            Self.writes.append(Write(path: path, ifMatch: sent["if_match"] ?? "", blob: sent["blob"] ?? ""))
            Self.version! += 1
            if Self.conflicts > 0 {
                Self.conflicts -= 1
                return (409, "version conflict", [:])
            }
            return (200, #"{"version":"\#(Self.version!)"}"#, [:])
        }
    }

    private func sentBody() -> Data {
        guard let s = request.httpBodyStream else { return request.httpBody ?? Data() }
        s.open()
        defer { s.close() }
        var out = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while case let n = s.read(&buf, maxLength: buf.count), n > 0 { out.append(contentsOf: buf[0..<n]) }
        return out
    }
}
