import XCTest

// 🤖 Signing out of a phone that holds a key the account doesn't have, against
// tools/fake-home.mjs: its list has another key to every space here.
final class SignOutUITests: FakeHomeTestCase {
    /// The phone's own copies of the fake home's spaces. Unnamed, so a name on
    /// screen says the list has been read.
    private func spaces(_ hosts: [String], pub: String = "phone-pub") -> String {
        let rows = hosts.map {
            ["origin": "https://\($0).invalid", "deviceToken": "phone-token", "screenName": "Sam", "userPub": pub,
             "userPriv": pub == "list-pub" ? "list-priv" : "phone-priv", "myUserId": "u1", "groupName": ""]
        }
        return String(decoding: try! JSONEncoder().encode(rows), as: UTF8.self)
    }

    private func signOut() {
        button("Account").tap()
        XCTAssertTrue(button("Sign out").waitForExistence(timeout: 5))
        button("Sign out").tap()
    }
    private var anyway: XCUIElement { button("Sign out anyway") }

    func testItSaysWhichKeysArentSaved() throws {
        for l in ["light", "dark"] {
            look = l
            otherDevice("list")
            launch("one.wait", key: Self.key, spaces: spaces(["choir"]))
            see("Choir")
            signOut()
            see("key to Choir isn’t saved")
            see("Your account has a different key to Choir.")
            try picture("signout-one")
            app.terminate()

            launch("many.wait", key: Self.key, spaces: spaces(["choir", "rowing", "book-club"]))
            see("Book club")
            signOut()
            see("keys to 3 spaces aren’t saved")
            see("different keys to Choir, Rowing and Book club.")
            try picture("signout-many")
            app.terminate()
        }
    }

    func testCancelKeepsItAndSignOutAnywaySignsOut() {
        otherDevice("list")
        launch("one.wait", key: Self.key, spaces: spaces(["choir"]))
        see("Choir")
        signOut()
        XCTAssertTrue(anyway.waitForExistence(timeout: 10))
        button("Cancel").tap()
        XCTAssertTrue(anyway.waitForNonExistence(timeout: 5))
        see("Choir")
        signOut()
        XCTAssertTrue(anyway.waitForExistence(timeout: 10))
        anyway.tap()
        see("Continue with Apple", 25)
        XCTAssertFalse(app.staticTexts["Choir"].exists)
    }

    func testASavedKeyGetsTheUsualQuestion() {
        otherDevice("list")
        launch("one.wait", key: Self.key, spaces: spaces(["choir"], pub: "list-pub"))
        see("Choir")
        signOut()
        XCTAssertTrue(button("Sign Out & Clear This").waitForExistence(timeout: 10))
        XCTAssertFalse(anyway.exists)
    }
}
