import XCTest

// 🤖 The iPhone's approval sheet, every state a person can meet: a signed-in
// phone, and a made-up iPad that asks to be let in.
final class ApprovalSheetUITests: FakeHomeTestCase {
    private var behind: [String] = []

    private func see(_ name: String, _ text: String, _ buttons: [String]) throws {
        see(text, 25) // the phone looks every 15 seconds
        try check("approve-" + name, buttons: buttons, behind: behind)
    }

    func testEveryStateInLightDarkAndTheLargestText() throws {
        continueAfterFailure = true // one bad screen shouldn't hide the next
        for l in ["light", "dark", "largest"] {
            look = l
            otherDevice("end")
            launch("both.wait", key: String(repeating: "A", count: 43))
            see("Welcome to Eleven")
            behind = app.buttons.allElementsBoundByIndex.map(\.label)

            otherDevice("ask?slow")
            try see("asking", "Getting the code", ["Later", "Not me"])
            otherDevice("answer")
            try see("compare", "The iPad should show", ["Later", "Allow", "Not me"])
            otherDevice("end")
            try see("expired", "That request is no longer open.", ["Close", "Close"]) // the bar's, and the screen's
            otherDevice("ask")
            try see("replaced", "The device asked again.", ["Close", "Show the new code", "Close"])
            button("Show the new code").tap()
            see("The iPad should show")
            button("Not me").tap()
            try see("no", "Blocked", ["Close", "Close"])
            put(away: "Blocked")

            otherDevice("ask?wrong")
            try see("refused", "Don't allow this request", ["Close", "Close"])
            put(away: "Don't allow this request")

            otherDevice("ask")
            see("The iPad should show", 25)
            Thread.sleep(forTimeInterval: 1) // Allow waits for the code to be seen
            button("Allow").tap()
            see("That iPad can open your spaces now.")
            try picture("approve-done") // it closes itself in a moment: no time for the audit
            XCTAssertTrue(app.staticTexts["Done"].waitForNonExistence(timeout: 15), "it puts itself away")
        }
    }

    private func put(away title: String) {
        button("Close").tap()
        XCTAssertTrue(app.staticTexts[title].waitForNonExistence(timeout: 10))
    }
}
