import CoreGraphics
import Foundation
import XCTest
@testable import LChatCore

// 🤖 Admin's Name and photo, and Server, on the iPhone and Mac: what's sent when
// something is changed, sealed or not, and what's kept when somebody else got in
// first. The server is made up (AdminServer.swift), and does what
// internal/messenger/branding.go does.
@MainActor
final class AdminSpaceTests: XCTestCase {
    private let me = ECIES.generateUserKeypair()
    private let spaceKey = ECIES.randomAESKey()
    private var key: GroupKey { try! GroupKey(rawKey: spaceKey) }
    private let origin = "https://admin-space.test"
    /// The space's own copy of it all.
    nonisolated(unsafe) private var group: [String: Any] = [:]
    nonisolated(unsafe) private var photo: (Data, String)?
    private let jpeg = AdminSpaceTests.picture()

    override func setUp() async throws {
        AdminServer.reset()
        Keychain.testItems = [:]
        group = ["name": "Harbour Choir", "name_set": true, "description": "Tuesdays at 7.", "admin_name": "Aoife", "admin_email": "a@choir.example", "avatar": false, "entitlement": ""]
        AdminServer.gets["/api/admin/settings"] = ["update_auto": true, "update_download": true, "update_pin": "", "update_major": "", "update": ["build": "aaa1111", "semver": "1.4.0"]]
        AdminServer.gets["/api/instance-key"] = try ["wrapped": ECIES.wrap(rawKey: spaceKey, recipientPubB64: me.pub), "have": ["aoife"]] as [String: Any]
        AdminServer.does = { [unowned self] in self.change($0, $1, $2, $3) }
        shown()
    }
    override func tearDown() async throws { Keychain.testItems = nil; AdminServer.reset() }

    nonisolated private func shown() {
        group["avatar"] = photo != nil
        AdminServer.gets["/api/group"] = group
        AdminServer.gets["/api/server-avatar"] = photo
    }

    nonisolated private func change(_ path: String, _ body: [String: Any], _ raw: Data, _ url: URL) -> Int? {
        defer { shown() }
        let sealed = group["sealed"] as? Bool == true
        switch path {
        case "/api/admin/group":
            if sealed { return 409 }
            group.merge(body) { _, new in new }
        case "/api/group-description":
            if sealed { return 409 }
            group.merge(body) { _, new in new }
        case "/api/admin/settings":
            if let alt = body["avatar_alt"] { if sealed { return 409 }; group["avatar_alt"] = alt }
        case "/api/admin/server-avatar":
            if sealed { return 409 }
            photo = (raw, "image/jpeg")
            group["avatar_at"] = (group["avatar_at"] as? Int ?? 0) + 1
            group["avatar_alt"] = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "alt" }!.value!
        case "DELETE /api/admin/server-avatar":
            photo = nil
            group["avatar_alt"] = ""
        case "/api/admin/branding/seal":
            if body["branding_was"] as? String != group["branding_blob"] as? String ?? "" { return 409 }
            if let s = body["avatar_sealed"] as? String { photo = (Data(s.utf8), "application/vnd.lchat.sealed") } else if photo?.1 != "application/vnd.lchat.sealed" { photo = nil }
            for k in ["description", "admin_name", "admin_email", "avatar_alt"] { group[k] = "" }
            group["name"] = "Eleven"
            group["sealed"] = true
            for k in ["branding_blob", "branding_salt", "branding_key_sealed"] { group[k] = body[k] }
        case "/api/admin/branding/unseal":
            if !sealed || body["branding_was"] as? String != group["branding_blob"] as? String { return 409 }
            for k in ["sealed", "branding_blob", "branding_salt", "branding_key_sealed"] { group[k] = nil }
            group.merge(body.filter { $0.key != "branding_was" }) { _, new in new }
            photo = nil
        default: break
        }
        return nil
    }

    private func model() async -> AdminModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let instance = SavedInstance(origin: origin, deviceToken: "t", screenName: "Aoife", userPub: me.pub, userPriv: me.priv, myUserId: "aoife")
        let m = AdminModel(store: ThreadStore(instance: instance), api: LChatAPI(baseURL: URL(string: origin)!, token: "t", session: URLSession(configuration: config)))
        await m.loadSpace()
        return m
    }

    /// What's in the sealed blob, opened with the copy everyone in the space has.
    private func opened(_ with: GroupKey? = nil) throws -> [String: Any] {
        struct Copy: Decodable { let b: String }
        let b = try (with ?? key).decryptJSON(Copy.self, blob: XCTUnwrap(group["branding_key_sealed"] as? String)).b
        let k = try SealedBrandingCrypto.deriveKey(b: b, saltB64url: XCTUnwrap(group["branding_salt"] as? String))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: k.decryptData(blob: XCTUnwrap(group["branding_blob"] as? String))) as? [String: Any])
    }
    private func openedPhoto() throws -> Data {
        struct Copy: Decodable { let b: String }
        let b = try key.decryptJSON(Copy.self, blob: XCTUnwrap(group["branding_key_sealed"] as? String)).b
        let k = try SealedBrandingCrypto.deriveKey(b: b, saltB64url: XCTUnwrap(group["branding_salt"] as? String))
        return try k.decryptBytes(XCTUnwrap(Data(base64urlEncoded: String(decoding: XCTUnwrap(photo).0, as: UTF8.self))))
    }

    private static func picture() -> Data {
        let c = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return jpegData(from: c.makeImage()!)!
    }

    // MARK: the words

    func testOnlyWhatWasWrittenIsSent() async throws {
        let m = await model()
        XCTAssertEqual(m.draft[.name], "Harbour Choir")
        XCTAssertEqual(m.draft[.admin_email], "a@choir.example")
        m.draft[.description] = "Half a sen"
        group["admin_name"] = "Ben" // another admin, meanwhile
        shown()
        await m.loadSpace()
        XCTAssertEqual(m.draft[.admin_name], "Ben")
        XCTAssertEqual(m.draft[.description], "Half a sen", "what's being written isn't touched")
        m.draft[.name] = " Harbour Singers "
        group["admin_name"] = "Chidi"
        shown()
        let said = await m.saveSpace()
        XCTAssertEqual(said, "Saved.")
        XCTAssertEqual(AdminServer.sent("/api/admin/group") as? [String: String], ["name": "Harbour Singers", "admin_name": "Chidi", "admin_email": "a@choir.example"])
        XCTAssertEqual(group["description"] as? String, "Half a sen")
        XCTAssertEqual(m.draft[.name], "Harbour Singers")
        XCTAssertEqual(m.draft[.admin_name], "Chidi")
        XCTAssertEqual(m.store.instanceName, "Harbour Singers")

        // Nothing written, nothing sent.
        let n = AdminServer.posts.count
        let again = await m.saveSpace()
        XCTAssertEqual(again, "Saved.")
        XCTAssertEqual(AdminServer.posts.count, n)
        // Emptying one empties it.
        m.draft[.admin_name] = ""
        _ = await m.saveSpace()
        XCTAssertEqual(group["admin_name"] as? String, "")
        XCTAssertEqual(group["name"] as? String, "Harbour Singers")
    }

    func testWhatCantBeSaved() async throws {
        let m = await model()
        m.draft[.name] = "  "
        var said = await m.saveSpace()
        XCTAssertEqual(said, AdminSpaceWords.invalid)
        m.draft[.name] = "Choir"
        m.draft[.admin_email] = "not an address"
        said = await m.saveSpace()
        XCTAssertEqual(said, AdminSpaceWords.invalid)
        XCTAssertEqual(AdminServer.posts.count, 0)
        m.draft[.admin_email] = ""
        AdminServer.status["/api/admin/group"] = 400
        said = await m.saveSpace()
        XCTAssertEqual(said, AdminSpaceWords.invalid)
        AdminServer.status["/api/admin/group"] = 500
        said = await m.saveSpace()
        XCTAssertEqual(said, AdminWords.failed)
        XCTAssertEqual(m.draft[.name], "Choir", "what was written is still there")
        XCTAssertEqual(m.space?.words[.name], "Harbour Choir")
        AdminServer.status = [:]
        said = await m.saveSpace()
        XCTAssertEqual(said, "Saved.")
        XCTAssertEqual(group["name"] as? String, "Choir")
    }

    func testReadingItFails() async throws {
        AdminServer.gets["/api/admin/settings"] = nil
        let m = await model()
        XCTAssertNil(m.space)
        XCTAssertTrue(m.spaceFailed)
        AdminServer.gets["/api/admin/settings"] = ["update_auto": false]
        await m.loadSpace()
        XCTAssertFalse(m.spaceFailed)
        AdminServer.gets["/api/group"] = nil
        await m.loadSpace()
        XCTAssertEqual(m.space?.words[.name], "Harbour Choir", "what was read is still there")
    }

    func testTheRules() {
        for ok in ["Harbour Choir", String(repeating: "é", count: 60), String(repeating: "🎶", count: 60)] { XCTAssertTrue(AdminSpaceWords.valid(name: ok), ok) }
        for no in ["", String(repeating: "a", count: 61)] { XCTAssertFalse(AdminSpaceWords.valid(name: no), no) }
        XCTAssertTrue(AdminSpaceWords.valid() && AdminSpaceWords.valid(contact: "", email: "") && AdminSpaceWords.valid(email: "hello@harbourchoir.example"))
        XCTAssertFalse(AdminSpaceWords.valid(contact: String(repeating: "a", count: 61)))
        for no in ["hello", "hello@choir", "@choir.example", "a b@choir.example", String(repeating: "a", count: 120) + "@b.c"] { XCTAssertFalse(AdminSpaceWords.valid(email: no), no) }
        XCTAssertEqual(AdminSpaceDraft.cut(String(repeating: "👩‍👩‍👧", count: 40), .name), String(repeating: "👩‍👩‍👧", count: 12), "never half of one")
        XCTAssertEqual(AdminSpaceDraft.cut(String(repeating: "é", count: 200), .avatar_alt).utf8.count, 300)
    }

    // MARK: the photo

    func testThePhoto() async throws {
        let m = await model()
        XCTAssertEqual(m.photo, .absent)
        var said = await m.savePhoto(Data("not a picture".utf8))
        XCTAssertEqual(said, AdminWords.failed)
        said = await m.savePhoto(jpeg)
        XCTAssertEqual(said, "Photo saved.")
        XCTAssertEqual(photo?.0.prefix(2), Data([0xFF, 0xD8]))
        XCTAssertEqual(m.photo, .there(photo!.0))
        said = await m.describePhoto(" Twenty people & a dog? ")
        XCTAssertEqual(said, "Saved.")
        XCTAssertEqual(group["avatar_alt"] as? String, "Twenty people & a dog?")
        // Another photo keeps the description.
        said = await m.savePhoto(jpeg)
        XCTAssertEqual(group["avatar_alt"] as? String, "Twenty people & a dog?")
        // One somebody else added is read.
        photo = (Data("theirs".utf8), "image/jpeg")
        group["avatar_at"] = 99
        shown()
        await m.loadSpace()
        XCTAssertEqual(m.photo, .there(Data("theirs".utf8)))
        AdminServer.status["DELETE /api/admin/server-avatar"] = 500
        said = await m.removePhoto()
        XCTAssertEqual(said, "Couldn't remove the photo.")
        XCTAssertEqual(m.space?.hasPhoto, true)
        AdminServer.status = [:]
        said = await m.removePhoto()
        XCTAssertEqual(said, "Photo removed.")
        XCTAssertEqual(m.photo, .absent)
        XCTAssertEqual(m.space?.words[.avatar_alt], "")
    }

    // MARK: sealing

    func testSealingIt() async throws {
        let m = await model()
        _ = await m.savePhoto(jpeg)
        _ = await m.describePhoto("A harbour")
        let bytes = try XCTUnwrap(photo).0
        var said = await m.setSealed(true)
        XCTAssertEqual(said, "Sealed. Invite links you make from now on will open it.")
        XCTAssertEqual(group["name"] as? String, "Eleven", "the server can't read it")
        XCTAssertEqual(try opened() as? [String: String], ["name": "Harbour Choir", "description": "Tuesdays at 7.", "admin_name": "Aoife", "admin_email": "a@choir.example", "avatar_alt": "A harbour", "avatar_mime": "image/jpeg"])
        XCTAssertEqual(try openedPhoto(), bytes)
        XCTAssertEqual(m.space?.sealed, true)
        XCTAssertEqual(m.space?.words[.name], "Harbour Choir")
        XCTAssertEqual(m.photo, .there(bytes))
        XCTAssertEqual(m.store.instanceName, "Harbour Choir")
        XCTAssertEqual(m.store.sealedInstanceName, "Harbour Choir")
        let b = SealedBrandingResolver.kept(origin: origin)
        XCTAssertNotNil(b.range(of: "^[a-z2-7]{10}$", options: .regularExpression), "the same shape as the web's")

        // Changed while it's sealed. Nothing goes where the server could read it.
        AdminServer.posts = []
        m.draft[.name] = "Quieter Choir"
        said = await m.saveSpace()
        XCTAssertEqual(said, "Saved.")
        XCTAssertEqual(try opened()["name"] as? String, "Quieter Choir")
        XCTAssertEqual(try openedPhoto(), bytes, "the photo is as it was")
        _ = await m.savePhoto(jpeg)
        XCTAssertEqual(try opened()["avatar_alt"] as? String, "A harbour")
        XCTAssertEqual(Set(AdminServer.posts.map(\.path)), ["/api/admin/branding/seal"])
        XCTAssertFalse(AdminServer.posts.contains { "\($0.body)".contains("Quieter") })
        XCTAssertEqual(SealedBrandingResolver.kept(origin: origin), b, "links made before still open it")
        XCTAssertEqual(m.store.instanceName, "Quieter Choir")
        said = await m.removePhoto()
        XCTAssertEqual(said, "Photo removed.")
        XCTAssertEqual(try opened()["avatar_alt"] as? String, "")

        said = await m.setSealed(false)
        XCTAssertEqual(said, "Not sealed any more. If you had a photo, add it again.")
        XCTAssertEqual(group["name"] as? String, "Quieter Choir")
        XCTAssertNil(group["branding_blob"])
        XCTAssertEqual(SealedBrandingResolver.kept(origin: origin), "")
        XCTAssertNil(m.store.sealedInstanceName)
    }

    /// What a later version of Eleven puts in the blob isn't lost.
    func testSomebodyElseGotInFirst() async throws {
        let m = await model()
        _ = await m.setSealed(true)
        var words = try opened()
        words["colour"] = "blue"
        words["description"] = "Theirs"
        let k = try SealedBrandingCrypto.deriveKey(b: SealedBrandingResolver.kept(origin: origin), saltB64url: group["branding_salt"] as! String)
        let theirs = try k.encryptData(JSONSerialization.data(withJSONObject: words))
        // It lands between this admin's read and their change.
        let real = AdminServer.does
        nonisolated(unsafe) var once = true
        AdminServer.does = { [unowned self] path, body, raw, url in
            if once, path.hasSuffix("/seal") { once = false; self.group["branding_blob"] = theirs }
            return real?(path, body, raw, url)
        }
        m.draft[.name] = "Mine"
        let said = await m.saveSpace()
        XCTAssertEqual(said, "Saved.")
        XCTAssertEqual(AdminServer.all("/api/admin/branding/seal").count, 3)
        let now = try opened()
        XCTAssertEqual([now["name"], now["description"], now["colour"]] as? [String], ["Mine", "Theirs", "blue"])

        // Always beaten to it: it stops asking.
        AdminServer.posts = []
        AdminServer.refuse["/api/admin/branding/seal"] = "somebody else changed this first"
        m.draft[.name] = "Never"
        let never = await m.saveSpace()
        XCTAssertEqual(never, AdminWords.failed)
        XCTAssertEqual(AdminServer.posts.count, 4)
        XCTAssertEqual(m.draft[.name], "Never")
    }

    /// Unsealed and sealed again by another admin, which makes a new key.
    func testThisDevicesCopyIsOld() async throws {
        let m = await model()
        _ = await m.setSealed(true)
        SealedBrandingResolver.keep("aaaaaaaaaa", origin: origin)
        await m.loadSpace()
        XCTAssertEqual(m.space?.words[.name], "Harbour Choir")
        XCTAssertNotEqual(SealedBrandingResolver.kept(origin: origin), "aaaaaaaaaa")

        // Neither copy opens it: nothing's shown, and nothing can be lost.
        SealedBrandingResolver.clearCache(origin: origin)
        AdminServer.gets["/api/instance-key"] = ["wrapped": "", "have": ["ben"]] as [String: Any]
        let other = await model()
        XCTAssertEqual(other.space?.sealed, true)
        XCTAssertEqual(other.draft[.name], "")
        AdminServer.posts = []
        other.draft[.name] = "Blank"
        let said = await other.saveSpace(), undone = await other.setSealed(false)
        XCTAssertEqual([said, undone], [AdminWords.failed, AdminWords.failed])
        XCTAssertEqual(AdminServer.posts.count, 0)
    }

    func testAPhotoThatCantBeReadStopsIt() async throws {
        let m = await model()
        _ = await m.savePhoto(jpeg)
        AdminServer.status["/api/server-avatar"] = 500
        let said = await m.setSealed(true)
        XCTAssertEqual(said, AdminWords.failed)
        XCTAssertNil(AdminServer.sent("/api/admin/branding/seal"), "or the photo would be gone")
        XCTAssertEqual(m.space?.sealed, false)
    }

    // MARK: server

    func testUpdates() async throws {
        let m = await model()
        var said = await m.setUpdates(["update_auto": false]) { $0.update_auto = false }
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent("/api/admin/settings") as? [String: Bool], ["update_auto": false])
        AdminServer.status["/api/admin/settings"] = 500
        said = await m.setUpdates(["update_pin": ""]) { $0.update_pin = "" }
        XCTAssertEqual(said, AdminWords.failed)

        var u = AdminSpace.Update(build: "aaa", checked_at: 5, available_version: "bbb", available_semver: "2.0.0")
        XCTAssertEqual(AdminSpaceWords.newer(u), "2.0")
        u.available_semver = nil
        XCTAssertEqual(AdminSpaceWords.newer(u), "bbb")
        u.checked_at = nil
        XCTAssertEqual(AdminSpaceWords.newer(u), "")
        XCTAssertEqual(AdminSpaceWords.newer(.init(build: "aaa", checked_at: 5, available_version: "aaa")), "")
        XCTAssertEqual(["0.12.0", "12.0.1", "", nil, "dev", "dev.1"].map(AdminSpaceWords.majorOf), ["0", "12", "", "", "", ""])
        XCTAssertEqual(AdminSpaceWords.spoken("2.1.3", "abc"), "2.1.3")

        var s = try XCTUnwrap(m.space)
        XCTAssertEqual(AdminServerPage.note(s), "")
        s.settings.update = .init(build: "aaa", checked_at: 5, available_version: "bbb", available_semver: "2.0.0", major_held: true)
        XCTAssertEqual(AdminServerPage.note(s), "Version 2.0 is ready, and is waiting for you.")
        s.settings.update_pin = "c7c211d6"
        XCTAssertEqual(AdminServerPage.note(s), "This space is being kept on version c7c211d6, so updates aren’t installed.")
        s.hosted = true
        XCTAssertEqual(AdminServerPage.note(s), "Updates are installed for you.")
    }

    func testANotification() async throws {
        let m = await model()
        for (n, line) in [(1, "Sent to 1 device."), (0, "Sent to 0 devices."), (1200, "Sent to \(1200.formatted()) devices.")] {
            AdminServer.replies["/api/admin/test-push"] = ["ok": true, "sent": n] as [String: Any]
            let said = await m.testNotification()
            XCTAssertEqual(said, line)
        }
        AdminServer.status["/api/admin/test-push"] = 500
        let said = await m.testNotification()
        XCTAssertEqual(said, "Couldn't send test")
    }

    /// Where everybody uses an app, no web page would make the new key.
    func testStartingWithANewKey() async throws {
        let m = await model()
        _ = await m.setSealed(true)
        AdminServer.posts = []
        AdminServer.status["/api/admin/instance-key/reset"] = 500
        var said = await m.startWithNewKey()
        XCTAssertEqual(said, AdminWords.failed)
        XCTAssertEqual(AdminServer.posts.count, 1)

        AdminServer.status = [:]
        let real = AdminServer.does
        AdminServer.does = { path, body, raw, url in
            if path == "/api/admin/instance-key/reset" { AdminServer.gets["/api/instance-key"] = ["wrapped": "", "have": []] as [String: Any] }
            if path == "/api/instance-key", let g = (body["grants"] as? [[String: String]])?.first { AdminServer.gets[path] = ["wrapped": g["wrapped"]!, "have": [g["user_id"]!]] as [String: Any] }
            return real?(path, body, raw, url)
        }
        said = await m.startWithNewKey()
        XCTAssertEqual(said, AdminSpaceWords.fixMade)
        let grant = try XCTUnwrap((AdminServer.sent("/api/instance-key")?["grants"] as? [[String: String]])?.first)
        XCTAssertEqual(grant["user_id"], "aoife")
        let made = try ECIES.unwrap(wrappedB64: grant["wrapped"]!, privPkcs8B64: me.priv)
        XCTAssertNotEqual(made, spaceKey)
        XCTAssertEqual(try GroupKey(rawKey: made).decryptString(blob: AdminServer.sent("/api/label")?["label_blob"] as? String ?? ""), "Aoife")
        XCTAssertEqual(try opened(GroupKey(rawKey: made))["name"] as? String, "Harbour Choir", "whoever joins can open the name")

        // Somebody's browser has made one already: theirs is the one.
        AdminServer.posts = []
        AdminServer.does = { path, _, _, _ in
            if path == "/api/admin/instance-key/reset" { AdminServer.gets["/api/instance-key"] = ["wrapped": "", "have": ["ben"]] as [String: Any] }
            return nil
        }
        said = await m.startWithNewKey()
        XCTAssertEqual(said, AdminSpaceWords.fixMade)
        XCTAssertNil(AdminServer.sent("/api/instance-key"))
        XCTAssertNil(AdminServer.sent("/api/admin/branding/seal"))

        // Nobody has one, and this one couldn't be left with the space.
        AdminServer.does = { path, _, _, _ in
            if path == "/api/admin/instance-key/reset" { AdminServer.gets["/api/instance-key"] = ["wrapped": "", "have": []] as [String: Any] }
            return path == "/api/instance-key" ? 500 : nil
        }
        said = await m.startWithNewKey()
        XCTAssertEqual(said, AdminSpaceWords.fixDone)
    }
}
