import XCTest

// 🤖 The locked screens as a person meets them (mockup 11), in the simulator
// against tools/fake-home.mjs: real taps, Apple's own accessibility audit on
// every screen, and a picture of each. Run through `./tools/dev test locked`,
// which starts the fake home; without it these skip.
final class LockedScreenUITests: FakeHomeTestCase {
    private func everyScreen() throws {
        launch("both.wait")
        see("Your spaces are locked on this iPhone.")
        try check("locked-both", buttons: ["Unlock from another device", "Use your phrase or another way"])
        button("Use your phrase or another way").tap()
        see("Other ways in")
        try check("sheet-both", buttons: ["Close", "Use your sign-in phrase", "Ask someone to re-invite you", "Add from a link",
                                          "Start fresh", "Use a different account", "Copy code"])
        button("Use your sign-in phrase").tap()
        see("Sign in with your phrase")
        try check("phrase", buttons: ["Show", "Unlock", "Cancel"])
        button("Cancel").tap()
        button("Unlock from another device").tap()
        see("Open Eleven on your other device")
        try check("waiting", buttons: ["Use your phrase or another way"])

        launch("key.wait")
        try check("locked-key", buttons: ["Unlock with your passkey", "Other ways to unlock"])
        launch("device.no")
        try check("locked-device", buttons: ["Unlock from another device", "I don’t have another device"])
        button("Unlock from another device").tap()
        see("Your other device said no.")
        try check("said-no", buttons: ["Ask again", "I don’t have another device"])
        launch("phrase.wait")
        try check("locked-phrase", buttons: ["Use your sign-in phrase", "I’ve lost my phrase"])
        button("I’ve lost my phrase").tap()
        see("Your spaces are locked with your phrase.")
        try check("sheet-phrase", buttons: ["Close", "Ask someone to re-invite you", "Add from a link",
                                            "Start fresh", "Use a different account", "Copy code"])
        button("Start fresh").tap()
        see("the ones on this iPhone will be added to your new list.")
        try check("fresh", buttons: ["Close", "Start fresh", "Not now"], behind: ["Use your sign-in phrase", "I’ve lost my phrase"])

        launch("both.codes")
        button("Unlock from another device").tap()
        see("Same code on both?")
        try check("codes", buttons: ["They match", "They don't match"])
        button("They match").tap()
        see("Now tap Allow on your other device")
        try check("allow", buttons: ["Use your phrase or another way"])

        launch("both.offline")
        see("You may be offline.")
        try check("offline", buttons: ["Try again"])
        launch("both.ended")
        see("signed out of Eleven")
        try check("signed-out", buttons: ["Continue with Apple", "Other ways to sign in"])
    }

    func testEveryScreenInLightDarkAndTheLargestText() throws {
        continueAfterFailure = true // one bad screen shouldn't hide the next
        for l in ["light", "dark", "largest"] { look = l; try everyScreen() }
    }

    func testAnotherDeviceOpensTheList() {
        launch("both.allow")
        XCTAssertTrue(button("Unlock from another device").waitForExistence(timeout: 15))
        button("Unlock from another device").tap()
        // Looking in the sheet: the code comes and gets them.
        button("Use your phrase or another way").tap()
        XCTAssertTrue(button("They match").waitForExistence(timeout: 15))
        button("They match").tap()
        see("Welcome to Eleven")
    }

    func testThePhraseOpensTheList() {
        launch("both.wait")
        XCTAssertTrue(button("Use your phrase or another way").waitForExistence(timeout: 15))
        button("Use your phrase or another way").tap()
        button("Use your sign-in phrase").tap()
        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("correct-horse-battery-staple-orbit-velvet-lantern\n")
        see("Welcome to Eleven", 25)
    }

    func testAnotherWayTakesTheRequestBack() {
        launch("both.wait")
        XCTAssertTrue(button("Unlock from another device").waitForExistence(timeout: 15))
        button("Unlock from another device").tap()
        see("Open Eleven on your other device")
        button("Use your phrase or another way").tap()
        button("Use your sign-in phrase").tap()
        XCTAssertTrue(button("Cancel").waitForExistence(timeout: 10))
        button("Cancel").tap()
        see("Your spaces are locked on this iPhone.")
        XCTAssertTrue(button("Unlock from another device").exists, "as it was, not Ask again")
    }

    func testADifferentAccountSignsOut() {
        launch("device.wait")
        XCTAssertTrue(button("I don’t have another device").waitForExistence(timeout: 15))
        button("I don’t have another device").tap()
        button("Use a different account").tap()
        see("Secure group chat")
    }
}
