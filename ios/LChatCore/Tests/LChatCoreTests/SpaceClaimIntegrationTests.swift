import XCTest
@testable import LChatCore

// 🤖 End-to-end proof of the native claim pipeline against a REAL lchat server
// (wire formats are exactly where a re-implementation lies). Skipped unless the
// env points at one — run locally with:
//
//   go build -o /tmp/lchat-itest ./cmd/lchat && LCHAT_ADMIN_TOKEN=itest-token \
//     LCHAT_DB=/tmp/lchat-itest.db ADDR=127.0.0.1:8091 /tmp/lchat-itest &
//   LCHAT_ITEST_ORIGIN=http://127.0.0.1:8091 LCHAT_ITEST_ADMIN_TOKEN=itest-token \
//     swift test --filter SpaceClaimIntegrationTests
//
// The test mints its own setup invite (the exact shape internal/setupinvite mints),
// claims it natively, and asserts the space is genuinely stood up: token valid,
// user in the roster, instance key minted + unwrappable, label decryptable,
// group named, setup marked complete.
final class SpaceClaimIntegrationTests: XCTestCase {
    /// 🤖 A token the space has cancelled is refused on the live connection, and
    /// the space confirms it: what lets a Mac turn to the saved list's key.
    @MainActor func testACancelledTokenIsNoticed() async throws {
        guard let origin = ProcessInfo.processInfo.environment["LCHAT_ITEST_ORIGIN"] else { throw XCTSkip("set LCHAT_ITEST_ORIGIN to run") }
        let token = "cancelled-" + UUID().uuidString
        let told = expectation(forNotification: SpaceKeys.tokenRefused, object: nil)
        let socket = try XCTUnwrap(ChatSocket(baseURL: URL(string: origin)!, token: token))
        socket.start()
        await fulfillment(of: [told], timeout: 5)
        socket.stop()
        XCTAssertTrue(SpaceKeys.isRefused(token))
    }

    func testClaimSetupInviteAgainstRealServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let origin = env["LCHAT_ITEST_ORIGIN"], let admin = env["LCHAT_ITEST_ADMIN_TOKEN"] else {
            throw XCTSkip("set LCHAT_ITEST_ORIGIN + LCHAT_ITEST_ADMIN_TOKEN to run")
        }
        let base = URL(string: origin)!

        // Mint a setup invite the way internal/setupinvite does (admin-token API).
        let t = InviteCrypto.randomSecret()
        let derived = try InviteCrypto.derive(t)
        var mint = URLRequest(url: base.appending(path: "/api/admin/key-invites"))
        mint.httpMethod = "POST"
        mint.setValue("Bearer " + admin, forHTTPHeaderField: "Authorization")
        mint.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mint.httpBody = try JSONSerialization.data(withJSONObject: [
            "id": derived.id, "claim_hash": derived.claimHash, "grants_admin": true,
            "expires": Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
        ])
        let (_, mintResp) = try await URLSession.shared.data(for: mint)
        XCTAssertEqual((mintResp as? HTTPURLResponse)?.statusCode, 200, "invite mint failed")

        // Claim it natively — the full pipeline.
        let inst = try await SpaceClaim.claim(setupLink: origin + "/join/setup#" + t,
                                              screenName: "Overnight Tester")
        XCTAssertEqual(inst.origin, origin)
        XCTAssertFalse(inst.deviceToken.isEmpty)
        XCTAssertFalse(inst.myUserId.isEmpty, "roster should already know us")

        // The token works and the roster carries our (encrypted) label.
        let api = LChatAPI(baseURL: base, token: inst.deviceToken)
        let me = await api.roster().first { $0.user_id == inst.myUserId }
        XCTAssertNotNil(me)
        XCTAssertEqual(me?.public_key, inst.userPub)

        // First-member instance-key mint: our wrapped copy exists and opens
        // with our private key; the published label decrypts under it.
        let status = await api.instanceKeyStatus()
        let wrapped = try XCTUnwrap(status?.wrapped, "instance key should be minted + granted to us")
        let raw = try ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: inst.userPriv)
        if let labelBlob = me?.label_blob {
            let label = try GroupKey(rawKey: raw).decryptString(blob: labelBlob)
            XCTAssertEqual(label, "Overnight Tester")
        } else {
            XCTFail("label_blob should be published at claim time")
        }

        // The minimal native setup: name + setup_complete via the admin-ROLE
        // device token (never the admin token).
        let ok = await SpaceSetup.finish(origin: origin, token: inst.deviceToken,
                                         name: "Goes To Eleven")
        XCTAssertTrue(ok)
        let groupName = await api.groupName()
        XCTAssertEqual(groupName, "Goes To Eleven")

        // The setup conversation's contact-email step (setGroupSettings), which
        // could never succeed: the trio write carried an empty name — rejected
        // by setGroup — because it read a GET /api/admin/group that does not
        // exist. So: the email lands, AND the name it had to carry survives.
        let emailOK = await api.setGroupSettings(adminEmail: "admin@example.com")
        XCTAssertTrue(emailOK, "the contact email must save")
        let nameAfterEmail = await api.groupName()
        XCTAssertEqual(nameAfterEmail, "Goes To Eleven",
                       "writing the email must not clear the space's name")

        // And the mirror: a later name change must not silently clear the
        // email that is already stored (the same read, the other direction).
        let renamed = await api.setGroupSettings(name: "Renamed Space")
        XCTAssertTrue(renamed)
        let nameAfterRename = await api.groupName()
        XCTAssertEqual(nameAfterRename, "Renamed Space")
        struct GroupRead: Codable { let admin_email: String? }
        let after = try await api.getJSON("/api/group", GroupRead.self)
        XCTAssertEqual(after.admin_email, "admin@example.com",
                       "renaming the space must not clear the contact email")
        // Put the name back for the assertions further down.
        let restored = await api.setGroupSettings(name: "Goes To Eleven")
        XCTAssertTrue(restored)

        // A second claim of the same (single-use) invite must fail.
        do {
            _ = try await SpaceClaim.claim(setupLink: origin + "/join/setup#" + t,
                                           screenName: "Second Claimer")
            XCTFail("single-use invite claimed twice")
        } catch {}

        // A setup (admin-granting) claim lands in the SETUP conversation, so
        // the claim must NOT have created a welcome thread for the admin.
        let adminThreads = await api.threads()
        for th in adminThreads {
            guard th.kind == "self", let nb = th.name_blob, !nb.isEmpty,
                  let w = th.wrapped, !w.isEmpty,
                  let rawT = try? ECIES.unwrap(wrappedB64: w, privPkcs8B64: inst.userPriv),
                  let payload = try? GroupKey(rawKey: rawT)
                      .decryptJSON(AppThreadPayload.self, blob: nb) else { continue }
            XCTAssertNotEqual(payload.app, "welcome",
                              "an admin-granting claim must not create a welcome thread")
        }

        // ---- the joiner side (#1376): a MEMBER invite claimed natively ------
        // Mint a plain member invite (no grants_admin) and claim it as a
        // second person — the Mac/iOS "Add from link" path.
        let t2 = InviteCrypto.randomSecret()
        let derived2 = try InviteCrypto.derive(t2)
        var mint2 = URLRequest(url: base.appending(path: "/api/admin/key-invites"))
        mint2.httpMethod = "POST"
        mint2.setValue("Bearer " + admin, forHTTPHeaderField: "Authorization")
        mint2.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mint2.httpBody = try JSONSerialization.data(withJSONObject: [
            "id": derived2.id, "claim_hash": derived2.claimHash, "label": "Joiner",
            "expires": Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
        ])
        let (_, mint2Resp) = try await URLSession.shared.data(for: mint2)
        XCTAssertEqual((mint2Resp as? HTTPURLResponse)?.statusCode, 200, "member invite mint failed")

        let joiner = try await SpaceClaim.claim(setupLink: origin + "/join/member#" + t2,
                                                screenName: "")
        XCTAssertFalse(joiner.myUserId.isEmpty)

        // The joiner is keyless (the key exists, held by the admin, and no
        // grant has landed — no live holder answered the claim-time nudge)
        // and the claim must NOT have re-minted the instance key over it.
        let joinerAPI = LChatAPI(baseURL: base, token: joiner.deviceToken)
        let joinerStatus = await joinerAPI.instanceKeyStatus()
        XCTAssertNil(joinerStatus?.wrapped, "no holder was online to grant")
        XCTAssertEqual(joinerStatus?.have, [inst.myUserId],
                       "the admin's key stands — a joiner never re-mints")

        // The welcome app-thread exists, keyed to the joiner, its encrypted
        // name_blob naming the welcome app — what WelcomeLanding.threadToLand
        // scans for, so the bundled flow runs and asks the name.
        let joinerThreads = await joinerAPI.threads()
        let welcome = joinerThreads.first { th in
            guard th.kind == "self", let nb = th.name_blob, !nb.isEmpty,
                  let w = th.wrapped, !w.isEmpty,
                  let rawT = try? ECIES.unwrap(wrappedB64: w, privPkcs8B64: joiner.userPriv),
                  let payload = try? GroupKey(rawKey: rawT)
                      .decryptJSON(AppThreadPayload.self, blob: nb) else { return false }
            return payload.app == "welcome"
        }
        XCTAssertNotNil(welcome, "a member-invite claim creates Eleven's welcome thread (#1376)")
    }
    // 🤖 Named to sort AFTER testClaimSetupInviteAgainstRealServer: that test
    // needs a fresh server (its claimer mints the instance key), and XCTest
    // runs a class's tests alphabetically.
    // Flow 4 (review P0-6): an invite opened by someone ALREADY in the
    // space never mints a second member. Plain member invite → just open
    // (and the invite stays unspent); co-admin invite → promoted; DM invite
    // → that chat, joined as the existing member.
    func testThenAdoptInvitesForASpaceYoureAlreadyIn() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let origin = env["LCHAT_ITEST_ORIGIN"], let admin = env["LCHAT_ITEST_ADMIN_TOKEN"] else {
            throw XCTSkip("set LCHAT_ITEST_ORIGIN + LCHAT_ITEST_ADMIN_TOKEN to run")
        }
        let base = URL(string: origin)!
        func mint(_ extra: [String: Any]) async throws -> String {
            let t = InviteCrypto.randomSecret()
            let d = try InviteCrypto.derive(t)
            var req = URLRequest(url: base.appending(path: "/api/admin/key-invites"))
            req.httpMethod = "POST"
            req.setValue("Bearer " + admin, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = ["id": d.id, "claim_hash": d.claimHash, "label": "Adopt",
                                       "expires": Int(Date().addingTimeInterval(3600).timeIntervalSince1970)]
            body.merge(extra) { _, b in b }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (_, resp) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200, "invite mint failed")
            return t
        }
        func live(_ t: String) async throws -> Bool {
            let d = try InviteCrypto.derive(t)
            let (data, _) = try await URLSession.shared.data(from: base.appending(path: "/api/key-invite/\(d.id)"))
            struct Info: Decodable { let ok: Bool? }
            return (try? JSONDecoder().decode(Info.self, from: data))?.ok == true
        }

        // Someone already in the space (a member, via a plain invite).
        let tMember = try await mint([:])
        let me = try await SpaceClaim.claim(setupLink: origin + "/join/m#" + tMember, screenName: "Sam")
        let api = LChatAPI(baseURL: base, token: me.deviceToken)

        // 1. A plain member invite: open the space, spend nothing.
        let tPlain = try await mint([:])
        let plain = try await SpaceClaim.adopt(link: origin + "/join/m#" + tPlain, as: me)
        XCTAssertEqual(plain, .open)
        let plainStillLive = try await live(tPlain)
        XCTAssertTrue(plainStillLive, "an unspent member invite can be passed on")

        // 2. A co-admin invite: the existing member is promoted.
        let tAdmin = try await mint(["grants_admin": true])
        let promoted = try await SpaceClaim.adopt(link: origin + "/join/a#" + tAdmin, as: me)
        XCTAssertEqual(promoted, .promoted)
        let adminSpent = try await live(tAdmin)
        XCTAssertFalse(adminSpent, "the co-admin invite is used up")

        // 3. A DM invite another member minted ("message me") — opened by
        // someone already in the space, it joins that chat as themselves.
        let tOther = try await mint([:])
        let other = try await SpaceClaim.claim(setupLink: origin + "/join/m#" + tOther, screenName: "Priya")
        let tDM = InviteCrypto.randomSecret()
        let dDM = try InviteCrypto.derive(tDM)
        let threadKey = ECIES.randomAESKey()
        let sealed = try dDM.wrapKey.encryptJSON(["threadKey": threadKey.base64urlEncodedString(), "from": "Sam"])
        let selfWrapped = try ECIES.wrap(rawKey: threadKey, recipientPubB64: other.userPub)
        let labelBlob = try GroupKey(rawKey: ECIES.randomAESKey()).encryptJSON("Friend")
        var inv = URLRequest(url: base.appending(path: "/api/invites"))
        inv.httpMethod = "POST"
        inv.setValue("application/json", forHTTPHeaderField: "Content-Type")
        inv.httpBody = try JSONSerialization.data(withJSONObject: [
            "token": other.deviceToken, "id": dDM.id, "label_blob": labelBlob, "wrapped": sealed,
            "self_wrapped": selfWrapped, "claim_hash": dDM.claimHash,
        ])
        let (_, invResp) = try await URLSession.shared.data(for: inv)
        XCTAssertEqual((invResp as? HTTPURLResponse)?.statusCode, 200, "DM invite mint failed")
        let dm = try await SpaceClaim.adopt(link: origin + "/join/d#" + tDM, as: me)
        guard case .openThread(let tid) = dm else { return XCTFail("a DM invite opens its chat, got \(dm)") }
        XCTAssertFalse(tid.isEmpty)

        // Never a second identity: the chat's people are exactly the two
        // members who already existed (the placeholder never gets a key).
        let keyed = Set(await api.roster().map(\.public_key).filter { !$0.isEmpty })
        XCTAssertEqual(keyed, [me.userPub, other.userPub],
                       "the DM pairs the two existing members — no new identity appears")
        let myThreads = await api.threads()
        XCTAssertTrue(myThreads.contains { $0.id == tid }, "the DM is ours, as ourselves")
    }
}
