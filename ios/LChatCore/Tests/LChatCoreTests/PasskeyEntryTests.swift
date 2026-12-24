import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 "Fix this", natively: a passkey getting its own key to the saved list
// (PasskeyEntry.swift). The same rules as home/test/passkeyentry.test.mjs,
// against a stand-in for home's blob and anchors.
final class PasskeyEntryTests: XCTestCase {
    private let client = HomeClient(base: URL(string: "https://key-fix.test")!)
    private let dek = HomeCrypto.generateDEK()
    private let prf = Data(repeating: 1, count: 32)
    private var kek: SymmetricKey { HomeCrypto.kekFromPRF(prf) }
    private var session: HomeSession { HomeSession(token: "t", credentialID: "", dek: dek) }

    override func setUpWithError() throws {
        FakeList.reset()
        URLProtocol.registerClass(FakeList.self)
        FakeList.bytes = try list(["device/x": "d"])
        FakeList.passkeys = ["mine", "other"]
    }
    override func tearDown() { URLProtocol.unregisterClass(FakeList.self) }

    private func list(_ keys: [String: String], dek: SymmetricKey? = nil) throws -> Data {
        try HomeCrypto.sealBlob(objJSON: Data(#"{"v":1,"servers":[{"url":"https://a.test"}],"newer":7}"#.utf8), dek: dek ?? self.dek, keys: keys)
    }
    private func add(wanted: () -> Bool = { true }) async throws -> PasskeyEntry.Outcome {
        try await PasskeyEntry.add(credentialID: "mine", kek: kek, session: session, client: client, wanted: wanted)
    }
    private func keys() throws -> [String: String] { try HomeCrypto.unpack(FakeList.bytes!).keys }

    func testTheKeyOpensTheListAfterwardsAndNothingElseChanged() async throws {
        let body = try HomeCrypto.unpack(FakeList.bytes!).body
        let how = try await add()
        XCTAssertEqual(how, .added)
        XCTAssertEqual(try keys()["device/x"], "d")
        XCTAssertEqual(try HomeCrypto.unpack(FakeList.bytes!).body, body, "only the header is rewritten")
        guard case .opened = try HomeVault.openWithPasskey(FakeList.bytes!, credentialID: "mine", prf: prf) else {
            return XCTFail("the key doesn't open it")
        }
    }

    func testAnEntryThatIsThereIsNeverReplaced() async throws {
        FakeList.bytes = try list(["mine": "made in another app"])
        let how = try await add()
        XCTAssertEqual(how, .there)
        XCTAssertEqual(try keys(), ["mine": "made in another app"])
        XCTAssertEqual(FakeList.writes, 0)
    }

    func testSomeoneElsesSaveIsKept() async throws {
        FakeList.saveFirst = try list(["device/x": "d", "device/new": "n"])
        let how = try await add()
        XCTAssertEqual(how, .added)
        XCTAssertEqual(Set(try keys().keys), ["device/x", "device/new", "mine"])
    }

    func testAnEntrySomeoneElseSavedMeanwhileIsKept() async throws {
        FakeList.saveFirst = try list(["device/x": "d", "mine": "theirs"])
        let how = try await add()
        XCTAssertEqual(how, .there)
        XCTAssertEqual(try keys()["mine"], "theirs")
    }

    func testAPasskeyThatIsNotOnTheAccountGetsNothing() async throws {
        FakeList.passkeys = ["other"]
        let how = try await add()
        XCTAssertEqual(how, .gone)
        XCTAssertEqual(FakeList.writes, 0)
    }

    func testTakenOffTheAccountWhileItSavedTheEntryGoesToo() async throws {
        FakeList.afterWrite = { FakeList.passkeys = ["other"] }
        let how = try await add()
        XCTAssertEqual(how, .gone)
        XCTAssertEqual(try keys(), ["device/x": "d"])
    }

    func testAListWithANewKeyIsLeftAlone() async throws {
        FakeList.bytes = try list(["device/x": "d"], dek: HomeCrypto.generateDEK())
        let how = try await add()
        XCTAssertEqual(how, .otherKey)
        XCTAssertEqual(FakeList.writes, 0)
    }

    func testNothingSavedYetAndSignedOutMeanwhile() async throws {
        let left = try await add(wanted: { false })
        XCTAssertEqual(left, .left)
        XCTAssertEqual(FakeList.writes, 0)
        FakeList.bytes = nil
        let unsaved = try await add()
        XCTAssertEqual(unsaved, .unsaved)
    }

    func testAListThatKeepsChangingIsAFailure() async throws {
        FakeList.alwaysConflict = true
        do {
            _ = try await add()
            XCTFail("said it saved")
        } catch {}
        XCTAssertNil(try keys()["mine"])
    }

    // ---- the step ------------------------------------------------------------------

    @MainActor func testTryAgainOnlySavesAgain() async throws {
        var asked = 0
        let m = KeyFixModel(ask: { asked += 1; return self.prf },
                            add: { try await PasskeyEntry.add(credentialID: "mine", kek: $0, session: self.session, client: self.client) })
        FakeList.offline = true
        var done = await m.go()
        XCTAssertNil(done)
        XCTAssertEqual(m.step, .save)
        XCTAssertTrue(m.failed)
        FakeList.offline = false
        done = await m.go()
        XCTAssertEqual(done, .opens)
        XCTAssertEqual(asked, 1, "the key was used once")
    }

    @MainActor func testAKeyThatCantUnlockLeadsToThePhrase() async {
        let m = KeyFixModel(ask: { nil }, add: { _ in XCTFail("nothing to save"); return .left })
        let done = await m.go()
        XCTAssertNil(done)
        XCTAssertEqual(m.step, .phrase)
        XCTAssertFalse(m.failed)
    }

    @MainActor func testPuttingTheSheetAwaySaysNothing() async {
        let m = KeyFixModel(ask: { throw CancellationError() }, add: { _ in .left })
        let done = await m.go()
        XCTAssertNil(done)
        XCTAssertEqual(m.step, .use)
        XCTAssertFalse(m.failed)
        XCTAssertFalse(m.busy)
    }

    @MainActor func testAnyOtherFailureAsksForTheKeyAgain() async {
        let m = KeyFixModel(ask: { throw HomeClientError.network }, add: { _ in .left })
        _ = await m.go()
        XCTAssertEqual(m.step, .use)
        XCTAssertTrue(m.failed)
    }

    @MainActor func testTakenOffTheAccountGoesBackWithoutSayingItWorked() async {
        let m = KeyFixModel(ask: { self.prf }, add: { _ in .gone })
        let done = await m.go()
        XCTAssertEqual(done, .gone)
    }
}

/// home's /api/blob and /api/anchors for one account.
private final class FakeList: URLProtocol {
    nonisolated(unsafe) static var bytes: Data?
    nonisolated(unsafe) static var version = 4
    nonisolated(unsafe) static var passkeys: [String] = []
    nonisolated(unsafe) static var writes = 0
    /// Another device saves this just before our first write lands.
    nonisolated(unsafe) static var saveFirst: Data?
    nonisolated(unsafe) static var afterWrite: (() -> Void)?
    nonisolated(unsafe) static var alwaysConflict = false
    nonisolated(unsafe) static var offline = false
    static func reset() {
        (bytes, version, passkeys, writes, saveFirst, afterWrite, alwaysConflict, offline) = (nil, 4, [], 0, nil, nil, false, false)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "key-fix.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard !Self.offline else { return client!.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        let (status, body) = answer()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: ["ETag": "\"\(Self.version)\""])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func answer() -> (Int, Data) {
        if request.url!.path == "/api/anchors" {
            let rows = Self.passkeys.map { #"{"kind":"passkey","id":"\#($0)"}"# }.joined(separator: ",")
            return (200, Data("{\"anchors\":[\(rows)]}".utf8))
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
        Self.afterWrite?()
        Self.afterWrite = nil
        return (200, Data(#"{"version":"\#(Self.version)"}"#.utf8))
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
