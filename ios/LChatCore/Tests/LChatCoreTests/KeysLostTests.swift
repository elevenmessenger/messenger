import XCTest
@testable import LChatCore

// 🤖 Signing out with a key the account doesn't have: when it's asked about, and
// the approved words, with their plurals, names and device filled in.
final class KeysLostTests: XCTestCase {
    private func inst(_ name: String, _ key: String = "here") -> SavedInstance {
        SavedInstance(origin: "https://\(name.lowercased().replacingOccurrences(of: " ", with: "-")).example", deviceToken: "t-" + key,
                      screenName: "Sam", userPub: "p-" + key, userPriv: "k-" + key, groupName: name)
    }
    private func lost(_ names: String...) throws -> KeysLost {
        let held = names.map { inst($0) }
        var keys = SpaceKeys()
        held.forEach { keys.saw("p-other", at: $0.origin) }
        return try XCTUnwrap(KeysLost(held, keys: keys))
    }

    func testOneSpace() throws {
        let q = try lost("Choir")
        XCTAssertEqual(q.title(device: "iPhone"), "This iPhone’s key to Choir isn’t saved")
        XCTAssertEqual(q.message(device: "iPhone"), "Your account has a different key to Choir. If you sign out, this iPhone’s key is removed, and chats that only it can open can’t be brought back.")
        XCTAssertEqual(q.title(device: "iPad"), "This iPad’s key to Choir isn’t saved")
    }

    func testSeveralSpaces() throws {
        let q = try lost("Choir", "Rowing", "Book club")
        XCTAssertEqual(q.title(device: "iPhone"), "This iPhone’s keys to 3 spaces aren’t saved")
        XCTAssertEqual(q.message(device: "iPhone"), "Your account has different keys to Choir, Rowing and Book club. If you sign out, this iPhone’s keys are removed, and chats that only they can open can’t be brought back.")
        let two = try lost("Choir", "Rowing")
        XCTAssertEqual(two.title(device: "Mac"), "This Mac’s keys to 2 spaces aren’t saved")
        XCTAssertTrue(two.message(device: "Mac").hasPrefix("Your account has different keys to Choir and Rowing. If you sign out, this Mac’s keys are removed"))
        XCTAssertEqual(try lost("Choir", "Rowing", "Book club", "Allotment").list, "Choir, Rowing, Book club and Allotment")
    }

    func testOnlyWhenTheAccountHasAnotherKey() {
        let choir = inst("Choir"), rowing = inst("Rowing")
        var keys = SpaceKeys()
        XCTAssertNil(KeysLost([choir], keys: keys), "never saved: the save before signing out sees to it, or says it couldn't")
        keys.saw("p-here", at: choir.origin)
        XCTAssertNil(KeysLost([choir], keys: keys), "saved")
        keys.saw("p-other", at: choir.origin)
        XCTAssertNil(KeysLost([choir], keys: keys), "the list has held this one, and moved on")
        keys.saw("p-other", at: rowing.origin)
        XCTAssertEqual(KeysLost([choir, rowing], keys: keys)?.names, ["Rowing"], "only the space it's about")

        // Joined again here, after the list had an older key: the save takes it.
        var again = SpaceKeys()
        again.saw("p-other", at: choir.origin)
        again.joined(choir, over: nil)
        XCTAssertNil(KeysLost([choir], keys: again))
        again.saw("p-third", at: choir.origin) // unless someone else saved one first
        XCTAssertEqual(KeysLost([choir], keys: again)?.names, ["Choir"])
    }

    /// The old list had this key; the new one has another, or no Choir at all.
    func testAfterStartingFreshElsewhere() {
        let choir = inst("Choir"), new = inst("Choir", "new")
        var keys = SpaceKeys()
        keys.saw([(choir.origin, "p-here")], freshAt: nil)
        XCTAssertNil(KeysLost([choir], keys: keys))
        keys.saw([], freshAt: 5000)
        XCTAssertNil(KeysLost([choir], keys: keys), "no other key: the save before signing out puts it back")
        var again = keys
        keys.saw([(choir.origin, "p-new")], freshAt: 5000)
        XCTAssertEqual(KeysLost([choir], keys: keys)?.names, ["Choir"])
        // Joined again on this device instead, and saved.
        again.joined(new, over: choir)
        again.saw([(choir.origin, "p-new")], freshAt: 5000)
        XCTAssertEqual(KeysLost([new], keys: again)?.names, ["Choir"])
        // Two accounts combined: another date, the same keys.
        var same = SpaceKeys()
        same.saw([(choir.origin, "p-here")], freshAt: nil)
        same.saw([(choir.origin, "p-here")], freshAt: 5000)
        XCTAssertNil(KeysLost([choir], keys: same))
    }

    func testAKeySetAsideCountsOnceUnderTheSpacesNameNow() {
        var keys = SpaceKeys()
        keys.saw("p-new", at: inst("Choir").origin)
        var old = inst("Choir", "old"), older = inst("Choir", "older")
        (old.groupName, older.groupName) = ("The choir", "The choir")
        keys.spaces[old.origin]?.setAside = [old, older]
        XCTAssertEqual(KeysLost([inst("Choir", "new")], keys: keys)?.names, ["Choir"])
        keys.forgetSetAside(at: old.origin)
        XCTAssertNil(KeysLost([inst("Choir", "new")], keys: keys))
    }

    func testTheWordsAreTheApprovedOnes() throws {
        for q in [try lost("Choir"), try lost("Choir", "Rowing")] {
            for s in [q.title(device: "iPhone"), q.message(device: "iPhone")] {
                XCTAssertFalse(s.contains("—") || s.contains("'"), s)
            }
        }
    }
}
