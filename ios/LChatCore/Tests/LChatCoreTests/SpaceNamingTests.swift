import XCTest
@testable import LChatCore

// 🤖 A space goes by its name on screen, never its technical address (Paul,
// 2026-11-05). The web twins are pinned in home/test/serverlist.test.mjs and
// home/test/joinreturn.test.mjs — keep the two sides saying the same thing.
final class SpaceNamingTests: XCTestCase {
    private func inst(_ origin: String, name: String = "") -> SavedInstance {
        SavedInstance(origin: origin, deviceToken: "t", screenName: "", userPub: "p", userPriv: "k",
                      groupName: name)
    }

    func testDisplayNameIsTheNameElseTheNeutralLabel() {
        XCTAssertEqual(inst("https://cnz.11ch.at", name: "Family").displayName, "Family")
        XCTAssertEqual(inst("https://cnz.11ch.at").displayName, SpaceNaming.unnamed)
        XCTAssertEqual(inst("https://cnz.11ch.at", name: "  ").displayName, SpaceNaming.unnamed)
        // An old address-only stub saved the host AS the name — not a name.
        XCTAssertEqual(inst("https://cnz.11ch.at", name: "cnz.11ch.at").displayName, SpaceNaming.unnamed)
        XCTAssertEqual(SpaceNaming.name("cnz.11ch.at", host: "cnz.11ch.at"), "")
    }

    func testNoLabelEverCarriesAnAddress() {
        for i in [inst("https://cnz.11ch.at"), inst("https://cnz.11ch.at", name: "cnz.11ch.at"),
                  inst("https://www.abc.11ch.at"), inst("https://a4f.11ch.at:8443")] {
            XCTAssertFalse(i.displayName.contains("11ch.at"), i.displayName)
        }
    }

    func testTwinDetailsOnlyForCollidingLabels() {
        let list = [
            inst("https://a.11ch.at", name: "Family"),
            inst("https://b.11ch.at", name: "family"),
            inst("https://c.11ch.at", name: "Book club"),
            inst("https://d.11ch.at"),
            inst("https://e.11ch.at"),
        ]
        let d = list.twinDetails
        XCTAssertEqual(d["https://a.11ch.at"], "a.11ch.at")
        XCTAssertEqual(d["https://b.11ch.at"], "b.11ch.at")
        XCTAssertEqual(d["https://c.11ch.at"], "", "a unique name needs no address")
        XCTAssertEqual(d["https://d.11ch.at"], "d.11ch.at", "several unnamed spaces are twins")
        XCTAssertEqual(list.pickerLabel(for: list[2]), "Book club")
        XCTAssertEqual(list.pickerLabel(for: list[0]), "Family (a.11ch.at)")
        XCTAssertEqual([inst("https://d.11ch.at")].twinDetails["https://d.11ch.at"], "",
                       "one unnamed space stands alone")
    }

    func testWhereLineOnlyOutsideElevenHosting() {
        XCTAssertEqual(SpaceNaming.whereLine(origin: "https://cnz.11ch.at"), "")
        XCTAssertEqual(SpaceNaming.whereLine(origin: "https://test-x.fi.dev.11ch.at"), "")
        XCTAssertEqual(SpaceNaming.whereLine(origin: "https://aqua-dune-54.spaces.elevenmessenger.com"), "")
        XCTAssertEqual(SpaceNaming.whereLine(origin: "https://chat.example.com"),
                       "This space lives at chat.example.com.")
        XCTAssertEqual(SpaceNaming.whereLine(origin: "http://127.0.0.1:8080"),
                       "This space lives at 127.0.0.1:8080.")
        XCTAssertFalse(SpaceNaming.elevenHosted("https://evil11ch.at"), "label boundary")
        XCTAssertFalse(SpaceNaming.elevenHosted("https://11ch.at"), "the apex is the redirector")
        XCTAssertFalse(SpaceNaming.elevenHosted("https://try-x.11relay.com"), "relays front any server")
        XCTAssertFalse(SpaceNaming.elevenHosted("http://cnz.11ch.at"))
        XCTAssertFalse(SpaceNaming.elevenHosted("https://cnz.11ch.at:8443"))
    }

    func testAddFromLinkCopyNamesTheSpaceNeverAnAddress() {
        XCTAssertEqual(AddFromLinkCopy.title(spaceName: "Family"), "Join Family?")
        XCTAssertEqual(AddFromLinkCopy.title(spaceName: ""), "Add this space?")
        XCTAssertTrue(AddFromLinkCopy.body(spaceName: "Family", device: "iPhone", state: .signedIn)
            .hasPrefix("You opened an invite for Family."))
        XCTAssertTrue(AddFromLinkCopy.body(spaceName: "", device: "iPhone", state: .signedIn)
            .hasPrefix("You opened an invite to a space."))
        XCTAssertTrue(AddFromLinkCopy.withoutSigningInBody(spaceName: "", device: "Mac")
            .contains("your access to this space"))
        let all = [AddLinkAccountState.signedIn, .sealed, .signedOut].flatMap { st in
            ["", "Family"].map { AddFromLinkCopy.body(spaceName: $0, device: "Mac", state: st) }
        } + ["", "Family"].flatMap { n in
            [AddFromLinkCopy.signInFirstBody(spaceName: n),
             AddFromLinkCopy.withoutSigningInBody(spaceName: n, device: "Mac"),
             AddFromLinkCopy.title(spaceName: n)]
        }
        for line in all {
            XCTAssertFalse(line.contains(".11ch.at"), line)
            XCTAssertFalse(line.contains(" ."), "no dangling empty name: \(line)")
        }
    }
}
