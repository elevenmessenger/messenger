import XCTest

final class SharedCoreUITests: XCTestCase {
    func testSharedCoreChatSendReceive() throws {
        continueAfterFailure = false
        guard let link = ProcessInfo.processInfo.environment["MOBILE_DEV_LINK"] else {
            throw XCTSkip("Run tools/dev test ios-mobile with the synthetic mobile rig")
        }
        let app = XCUIApplication()
        app.launchEnvironment["LCHAT_DEV_JOIN"] = link
        addUIInterruptionMonitor(withDescription: "Synthetic device permissions") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.buttons["Allow"].waitForExistence(timeout: 5) { springboard.buttons["Allow"].tap() }
        app.activate()
        // A fresh device lands on the spaces home screen before the thread list.
        let space = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "127.0.0.1")).firstMatch
        if space.waitForExistence(timeout: 12) { space.tap() }
        let chat = app.staticTexts["Mobile test"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 30), "Synthetic group not in native thread list")
        chat.tap()
        let incoming = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Hello Android and iOS from the real server")).firstMatch
        XCTAssertTrue(incoming.waitForExistence(timeout: 20), "Go history didn't reach the native feed")
        let composer = app.textViews.firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        // The floating composer moves during keyboard animation; type only
        // once UIKit has established keyboard focus on the actual text view.
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) {
            composer.doubleTap()
        }
        Thread.sleep(forTimeInterval: 0.5)
        composer.typeText("Sent from iOS native UI through Go")
        app.buttons["Send"].firstMatch.tap()
        let sent = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Sent from iOS native UI through Go")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 15), "Native send did not render")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "shared-core-ios-chat"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
