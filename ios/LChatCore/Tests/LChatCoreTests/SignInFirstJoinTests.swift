import XCTest
@testable import LChatCore

// 🤖 Sign-in-first joining (native): the pure pieces both apps share —
// the opened-URL gate the Mac's new universal-link path feeds through, the
// "already in this space" match that stops a post-sign-in join from spending
// an invite on a duplicate membership, the add-from-link copy's promise per
// account state, and the fresh-device welcome landing chooser.
final class InviteLinkReceiverTests: XCTestCase {
    private func pending(_ s: String) -> String? {
        URL(string: s).flatMap { pendingInviteLink(fromOpenedURL: $0) }
    }

    func testUniversalLinkReducesToTheInviteWithItsFragment() {
        XCTAssertEqual(pending("https://abc.11ch.at/join/join#e1.T~Ada"),
                       "https://abc.11ch.at/join/join#e1.T~Ada",
                       "a tapped https invite (the Mac's NSUserActivity webpageURL) passes through intact")
    }

    func testNonInviteURLsFallThrough() {
        XCTAssertNil(pending("https://abc.11ch.at/l/xyz"), "a permalink is not an invite")
        XCTAssertNil(pending("https://abc.11ch.at/join/join"), "no fragment secret → not an invite")
        XCTAssertNil(pending("https://abc.11ch.at/join/x#k=legacy"), "legacy #k= links stay rejected")
        XCTAssertNil(pending("elevenmessenger://home-session#abc"), "the sign-in handoff is not an invite")
    }

    func testCustomSchemeIncludingDevAltSchemes() {
        let encoded = "https%3A%2F%2Fabc.11ch.at%2Fjoin%2Fjoin%23e1.T"
        XCTAssertEqual(pending("elevenmessenger://add?url=\(encoded)"), "https://abc.11ch.at/join/join#e1.T")
        XCTAssertEqual(pending("elevenmessenger.alt-dev://add?url=\(encoded)"),
                       "https://abc.11ch.at/join/join#e1.T",
                       "a Mac dev alt's suffixed scheme carries the same add form")
        XCTAssertNil(pending("elevenmessengerx://add?url=\(encoded)"), "only the scheme or its dotted suffixes")
        XCTAssertNil(pending("elevenmessenger://add?url=https%3A%2F%2Fabc.11ch.at%2Fl%2Fx"),
                     "the scheme wrapping a non-invite is rejected")
    }

    func testSavedInstanceForInviteMatchesByOrigin() {
        let a = SavedInstance(origin: "https://abc.11ch.at", deviceToken: "t", screenName: "",
                              userPub: "p", userPriv: "k")
        let b = SavedInstance(origin: "https://Other.11ch.at/", deviceToken: "t", screenName: "",
                              userPub: "p", userPriv: "k")
        XCTAssertEqual(savedInstance(forInviteLink: "https://abc.11ch.at/join/j#e1.T", in: [a, b])?.id, a.id)
        XCTAssertEqual(savedInstance(forInviteLink: "https://other.11ch.at/join/j#e1.T", in: [a, b])?.id, b.id,
                       "case and a trailing slash don't hide a match")
        XCTAssertNil(savedInstance(forInviteLink: "https://new.11ch.at/join/j#e1.T", in: [a, b]))
        XCTAssertNil(savedInstance(forInviteLink: "https://abc.11ch.at:8443/join/j#e1.T", in: [a]),
                     "a different port is a different origin")
        XCTAssertNil(savedInstance(forInviteLink: "not a link", in: [a]))
    }
}

final class AddFromLinkCopyTests: XCTestCase {
    func testAlreadyInCopyNamesTheSpaceAndYou() {
        XCTAssertEqual(AddFromLinkCopy.alreadyInTitle(space: "Northwind"), "You're already in Northwind")
        XCTAssertTrue(AddFromLinkCopy.alreadyInBody(name: "Sam").contains("as Sam"))
        XCTAssertFalse(AddFromLinkCopy.alreadyInBody(name: "").contains("as ."), "no empty name")
        XCTAssertEqual(AddFromLinkCopy.alreadyInOpen(space: "Northwind"), "Open Northwind")
    }

    func testAccountState() {
        XCTAssertEqual(AddLinkAccountState(sessionExists: false, sessionSealed: false), .signedOut)
        XCTAssertEqual(AddLinkAccountState(sessionExists: false, sessionSealed: true), .signedOut,
                       "no session is signed out, whatever a stale sealed flag says")
        XCTAssertEqual(AddLinkAccountState(sessionExists: true, sessionSealed: true), .sealed)
        XCTAssertEqual(AddLinkAccountState(sessionExists: true, sessionSealed: false), .signedIn)
    }

    func testSignedOutCopyNeverClaimsSyncing() {
        let lines = [
            AddFromLinkCopy.body(spaceName: "Family", device: "iPhone", state: .signedOut),
            AddFromLinkCopy.pasteBody(device: "Mac", state: .signedOut),
            AddFromLinkCopy.withoutSigningInBody(spaceName: "", device: "Mac"),
        ]
        for line in lines {
            XCTAssertFalse(line.lowercased().contains("sync"), "signed-out copy promised a sync: \(line)")
            XCTAssertTrue(line.contains("only"), "signed-out copy says it's this device only: \(line)")
        }
        XCTAssertTrue(AddFromLinkCopy.body(spaceName: "Family", device: "Mac", state: .signedIn)
            .contains("syncs to your Eleven account"))
        XCTAssertTrue(AddFromLinkCopy.body(spaceName: "Family", device: "Mac", state: .sealed)
            .contains("once you unlock"), "a sealed account syncs only after the unlock")
    }

    func testCopyAvoidsMechanismWords() {
        let all = [
            AddFromLinkCopy.body(spaceName: "Family", device: "iPhone", state: .signedIn),
            AddFromLinkCopy.body(spaceName: "Family", device: "iPhone", state: .sealed),
            AddFromLinkCopy.body(spaceName: "Family", device: "iPhone", state: .signedOut),
            AddFromLinkCopy.pasteBody(device: "Mac", state: .signedIn),
            AddFromLinkCopy.pasteBody(device: "Mac", state: .sealed),
            AddFromLinkCopy.signInFirstBody(spaceName: "Family"),
            AddFromLinkCopy.signInFirstPasteBody,
            AddFromLinkCopy.withoutSigningInTitle,
            AddFromLinkCopy.withoutSigningInBody(spaceName: "Family", device: "iPhone"),
            AddFromLinkCopy.continueWithoutSigningIn,
            AddFromLinkCopy.signInInstead,
            AddFromLinkCopy.alreadyInTitle(space: "Northwind"),
            AddFromLinkCopy.alreadyInBody(name: "Sam"),
            AddFromLinkCopy.alreadyInBody(name: ""),
            AddFromLinkCopy.alreadyInOpen(space: "Northwind"),
        ]
        for line in all {
            XCTAssertFalse(line.lowercased().contains("passkey"), line)
            XCTAssertFalse(line.lowercased().contains("backup"), line)
        }
    }
}

@MainActor
final class WelcomeLandingChooserTests: XCTestCase {
    private func inst(_ name: String) -> SavedInstance {
        SavedInstance(origin: "https://\(name)-\(UUID().uuidString).invalid",
                      deviceToken: "tok", screenName: "", userPub: "pub", userPriv: "priv")
    }

    private func thread(app: String = "welcome", hidden: Bool = false, key: String = "k") -> ChatThread {
        ChatThread(id: "t-\(app)", kind: "self", title: "Eleven", preview: "", lastAt: 0,
                   unread: false, pinned: false, hidden: hidden, muted: nil,
                   members: ["u1"], threadKeyB64: key, avatar: nil,
                   isApp: true, appId: app, glyph: nil, badge: nil)
    }

    func testExactlyOneUnfinishedWelcomeIsChosen() async {
        let a = inst("a"), b = inst("b"), c = inst("c")
        let lists: [String: [ChatThread]] = [a.id: [thread(app: "todo")], b.id: [thread()], c.id: []]
        let chosen = await WelcomeLanding.soleUnfinishedWelcome(
            among: [a, b, c], threads: { lists[$0.id] ?? [] }, finished: { _, _ in false })
        XCTAssertEqual(chosen?.id, b.id)
    }

    func testTwoUnfinishedIsAmbiguousAndStaysHome() async {
        let a = inst("a"), b = inst("b")
        let chosen = await WelcomeLanding.soleUnfinishedWelcome(
            among: [a, b], threads: { _ in [self.thread()] }, finished: { _, _ in false })
        XCTAssertNil(chosen)
    }

    func testFinishedHiddenAndKeylessDontCount() async {
        let finished = inst("fin"), hidden = inst("hid"), keyless = inst("key"), live = inst("live")
        let lists: [String: [ChatThread]] = [
            finished.id: [thread()], hidden.id: [thread(hidden: true)],
            keyless.id: [thread(key: "")], live.id: [thread()],
        ]
        let chosen = await WelcomeLanding.soleUnfinishedWelcome(
            among: [finished, hidden, keyless, live],
            threads: { lists[$0.id] ?? [] },
            finished: { i, _ in i.id == finished.id })
        XCTAssertEqual(chosen?.id, live.id)
    }

    // The Mac selects the rail's head the moment a restore lands, and that
    // pane lands its own welcome (burning the flag) while the probe runs —
    // it must still count, or a SECOND unfinished space would look sole.
    func testAlreadyLandedStillCountsTowardAmbiguity() async {
        let head = inst("head"), other = inst("other")
        UserDefaults.standard.set(true, forKey: WelcomeLanding.flagKey(head))
        defer { UserDefaults.standard.removeObject(forKey: WelcomeLanding.flagKey(head)) }
        let chosen = await WelcomeLanding.soleUnfinishedWelcome(
            among: [head, other], threads: { _ in [self.thread()] }, finished: { _, _ in false })
        XCTAssertNil(chosen)
    }

    func testThePeekNeverBurnsTheLandedFlag() async {
        let a = inst("a")
        _ = await WelcomeLanding.soleUnfinishedWelcome(
            among: [a], threads: { _ in [self.thread()] }, finished: { _, _ in false })
        XCTAssertFalse(UserDefaults.standard.bool(forKey: WelcomeLanding.flagKey(a)),
                       "choosing the space must leave the landing to threadToLand on entry")
        let landed = await WelcomeLanding.threadToLand(instance: a, threads: [thread()])
        XCTAssertNotNil(landed)
    }

    func testNoSpacesNoLanding() async {
        let chosen = await WelcomeLanding.soleUnfinishedWelcome(
            among: [], threads: { _ in [] }, finished: { _, _ in false })
        XCTAssertNil(chosen)
    }
}
