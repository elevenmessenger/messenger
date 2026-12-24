import Foundation
import XCTest
@testable import LChatCore

final class SpaceProfileTests: XCTestCase {
    private func api(status: Int) -> LChatAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpaceProfileProtocol.self]
        return LChatAPI(baseURL: URL(string: "https://space-profile.test/")!,
                        token: String(status), session: URLSession(configuration: config))
    }

    func testProfileWritesRequireServerSuccess() async {
        for status in [200, 403, 500] {
            let client = api(status: status)
            let name = await client.postLabel(labelBlob: "sealed-name")
            let photo = await client.postAvatar(blobID: "photo", altBlob: "sealed-alt")
            let about = await client.postDescription(blob: "sealed-about")
            let clear = await client.postDescription(blob: "")
            let privacy = await client.setDMPrivacy("nobody")
            let away = await client.setAway(true)
            let level = await client.setTierShown("level", shown: false)
            for result in [name, photo, about, clear, privacy, away, level] {
                XCTAssertEqual(result, status == 200, "HTTP \(status) must be handled honestly")
            }
        }
    }

    /// 🤖 The server deletes someone who has joined only when told it means a member.
    func testRemovingAMemberSaysSo() async {
        for status in [200, 409] {
            for ban in [false, true] {
                let done = await api(status: status).adminRemoveUser(uid: "u1", ban: ban)
                XCTAssertEqual(done, status == 200)
            }
        }
    }

    func testRemovingPhotoClearsPhotoAndDescriptionAndRequiresSuccess() async {
        for status in [200, 403, 500] {
            let removed = await api(status: status).postAvatar(blobID: "", altBlob: "")
            XCTAssertEqual(removed, status == 200)
        }
    }

    func testDescriptionAndPhotoAltOpenWithTheSpaceKey() throws {
        let key = try GroupKey(rawKey: ECIES.randomAESKey())
        let body: [String: String] = [
            "user_id": "me", "label": "", "public_key": "pub",
            "description_blob": try key.encryptJSON("Hello from this space"),
            "avatar_alt_blob": try key.encryptJSON("A person beside a tree")
        ]
        var entry = try JSONDecoder().decode(RosterEntry.self,
            from: JSONSerialization.data(withJSONObject: body))
        entry.decryptProfileDetails(using: key)
        XCTAssertEqual(entry.about, "Hello from this space")
        XCTAssertEqual(entry.avatarAlt, "A person beside a tree")
        entry.decryptProfileDetails(using: try GroupKey(rawKey: ECIES.randomAESKey()))
        XCTAssertNil(entry.about, "Unreadable must remain distinct from an empty bio")
        XCTAssertNil(entry.avatarAlt)
    }

    func testOlderRosterAndTierRowsRemainCompatible() throws {
        var entry = try JSONDecoder().decode(RosterEntry.self,
            from: Data(#"{"user_id":"me","label":"Doc","public_key":"pub"}"#.utf8))
        entry.decryptProfileDetails(using: try GroupKey(rawKey: ECIES.randomAESKey()))
        XCTAssertEqual(entry.about, "")
        let tier = try JSONDecoder().decode(TierRow.self, from: Data(#"{"id":"level"}"#.utf8))
        XCTAssertNil(tier.visibility)
        XCTAssertNil(tier.hidden)
    }

    func testUserControlledLevelVisibilityDecodes() throws {
        let tier = try JSONDecoder().decode(TierRow.self,
            from: Data(#"{"id":"level","mine":true,"visibility":"user","hidden":true}"#.utf8))
        XCTAssertEqual(tier.visibility, "user")
        XCTAssertEqual(tier.hidden, true)
        XCTAssertEqual(tier.mine, true)
    }
}

private final class SpaceProfileProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        XCTAssertEqual(request.httpMethod, "POST")
        switch request.url!.path {
        case "/api/description":
            XCTAssertNotNil(body["description_blob"] as? String)
            XCTAssertNil(body["description"], "Only the encrypted blob belongs on the wire")
        case "/api/tiers/level/show": XCTAssertEqual(body["show"] as? Bool, false)
        case "/api/admin/users/u1/remove", "/api/admin/users/u1/ban":
            XCTAssertEqual(body["member"] as? Bool, true)
        case "/api/dm-privacy": XCTAssertEqual(body["dm_privacy"] as? String, "nobody")
        case "/api/presence": XCTAssertEqual(body["away"] as? Bool, true)
        case "/api/avatar":
            XCTAssertEqual(body["alt_blob"] as? String,
                           body["blob_id"] as? String == "" ? "" : "sealed-alt")
        case "/api/label": XCTAssertEqual(body["label_blob"] as? String, "sealed-name")
        default: XCTFail("Unexpected profile endpoint")
        }
        // The stub's token is the status to answer with; admin calls carry it as a bearer.
        let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        let status = Int(body["token"] as? String ?? bearer ?? "") ?? 500
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
