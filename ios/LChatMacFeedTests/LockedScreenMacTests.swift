import AppKit
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

// 🤖 The Mac's locked screens (mockup 11): the real views in an off-screen
// window over tools/fake-home.mjs, pressed through the accessibility tree the
// way VoiceOver does, with a picture of each. LockedScreenUITests is the
// iPhone's. Run through `./tools/dev test locked mac`; without its fake home
// these skip. The sign-in is kept in memory (Keychain.testItems), and
// setUp refuses to run in any host but the isolated one.
@MainActor
final class LockedScreenMacTests: MacScreenTestCase {
    private var app: MacAppState!
    private var model: MacHomeSignIn!

    override func setUp() async throws {
        try XCTSkipIf(HomeBase.url == HomeBase.production, "Run ./tools/dev test locked mac.")
        XCTAssertTrue(Bundle.main.bundleIdentifier?.hasSuffix(".feedtest") == true, "never over a real sign-in")
        Keychain.testItems = [:]
    }

    override func tearDown() async throws {
        if let sheet = window?.attachedSheet { window.endSheet(sheet) }
        window?.close()
        (window, app, model) = (nil, nil, nil)
        if Keychain.testItems != nil { HomeSessionStore.clear() }
        LockedOut.forgetTriedPasskeys()
        UserDefaults.standard.removeObject(forKey: MacHomeSignIn.lastSignInKey)
    }

    // ---- harness ---------------------------------------------------------------

    private func open(_ token: String, _ look: NSAppearance.Name = .aqua) async throws {
        try await tearDown()
        HomeSessionStore.save(HomeSession(token: token))
        await pause(0.3) // didChange, so the shared recheck starts from this sign-in
        SealedRecheck.shared.landed(.fresh(HomeSession(token: token)))
        app = MacAppState()
        model = MacHomeSignIn()
        let view = MacSignInExpiredGate(model: model) { [model] in
            MacUnlockDoors(model: model!, fills: true).padding(.vertical, 40)
        } expired: { [model] in
            MacSignedOutScreen(model: model!)
        }
        .environmentObject(app)
        .frame(width: 720, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        window = NSWindow(contentRect: NSRect(x: -4000, y: 200, width: 720, height: 540),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Locked screens"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: look)
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
    }

    /// Only these to press, and a picture.
    private func check(_ name: String, _ look: NSAppearance.Name, buttons want: [String], line: UInt = #line) async {
        for w in want { guard await see(w, line: line) else { return } }
        await pause(0.4)
        let have = items().filter(\.presses).map(\.words)
        XCTAssertEqual(have.count, want.count, "\(name): \(have)", line: line)
        picture("\(name)-\(look == .aqua ? "light" : "dark")", line: line)
    }

    // ---- the screens ---------------------------------------------------------------

    private func everyScreen(_ look: NSAppearance.Name) async throws {
        try await open("both.wait", look)
        await see("Your spaces are locked on this Mac.")
        await check("locked-both", look, buttons: ["Unlock from another device", "Use your phrase or another way"])
        await press("Use your phrase or another way")
        await check("sheet-both", look, buttons: ["Use your sign-in phrase", "Ask someone to re-invite you", "Add from a link",
                                                      "Start fresh", "Use a different account", "Copy code", "Close"])
        await press("Use your sign-in phrase")
        await see("Sign in with your phrase")
        await check("phrase", look, buttons: ["Show", "Unlock", "Cancel"])
        await press("Cancel")
        await press("Unlock from another device")
        await see("Open Eleven on your other device")
        await check("waiting", look, buttons: ["Use your phrase or another way"])

        try await open("key.wait", look)
        await check("locked-key", look, buttons: ["Unlock with your passkey", "Other ways to unlock"])
        try await open("phrase.wait", look)
        await check("locked-phrase", look, buttons: ["Use your sign-in phrase", "I’ve lost my phrase"])
        await press("I’ve lost my phrase")
        await press("Start fresh")
        await see("the ones on this Mac will be added to your new list.")
        await check("fresh", look, buttons: ["Start fresh", "Not now", "Close"])
        try await open("device.no", look)
        await check("locked-device", look, buttons: ["Unlock from another device", "I don’t have another device"])
        await press("Unlock from another device")
        await see("Your other device said no.")
        await check("said-no", look, buttons: ["Ask again", "I don’t have another device"])

        try await open("both.codes", look)
        await press("Unlock from another device")
        await see("Same code on both?")
        await check("codes", look, buttons: ["They match", "They don't match"])
        await press("They match")
        await see("Now tap Allow on your other device")
        await check("allow", look, buttons: ["Use your phrase or another way"])

        try await open("both.offline", look)
        await see("You may be offline.")
        await check("offline", look, buttons: ["Try again"])
        try await open("both.ended", look)
        await see("signed out of Eleven")
        await check("signed-out", look, buttons: ["Continue with Apple", "Other ways to sign in"])
    }

    func testEveryScreen() async throws { try await everyScreen(.aqua) }
    func testEveryScreenInTheDark() async throws { try await everyScreen(.darkAqua) }

    func testAnotherDeviceOpensTheList() async throws {
        try await open("both.allow")
        await press("Unlock from another device")
        await press("Use your phrase or another way") // the code comes and gets them
        await see("Same code on both?")
        XCTAssertNil(window.attachedSheet)
        await press("They match")
        for _ in 0..<80 where model.sessionSealed { await pause(0.1) }
        XCTAssertFalse(model.sessionSealed, "the handed-over key opened the list")
    }

    func testAnotherWayTakesTheRequestBack() async throws {
        try await open("both.wait")
        await press("Unlock from another device")
        await see("Open Eleven on your other device")
        await press("Use your phrase or another way")
        await press("Use your sign-in phrase")
        await press("Cancel")
        await check("back", .aqua, buttons: ["Unlock from another device", "Use your phrase or another way"])
    }

    // ---- signed out, with a passkey that signs in and can't open the list -----------

    /// First run, signed out, holding a made-up passkey (HomeAuth.testAnswer).
    private func signIn(_ token: String, passkey: String) async throws -> [URL] {
        try await tearDown()
        await pause(0.3)
        var opened: [URL] = []
        let browser = MacHomeSignIn.openInBrowser
        MacHomeSignIn.openInBrowser = { opened.append($0) }
        HomeAuth.testAnswer = "\(token)/\(passkey)/" + String(repeating: "A", count: 43)
        defer { HomeAuth.testAnswer = nil; MacHomeSignIn.openInBrowser = browser }
        app = MacAppState()
        model = MacHomeSignIn()
        window = NSWindow(contentRect: NSRect(x: -4000, y: 200, width: 720, height: 540),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Locked screens"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: MacFirstRun(model: model).environmentObject(app)
            .frame(width: 720, height: 540).background(Color(nsColor: .windowBackgroundColor)))
        window.orderBack(nil)
        await see("Welcome to Eleven")
        await model.signIn(into: app)
        return opened
    }

    func testAPasskeyWithNoKeyToTheListSignsInAndShowsTheLock() async throws {
        let opened = try await signIn("both.wait", passkey: "credBBBBBBBBBBBBBBBB")
        await see("Your saved key signs you in, but it can’t open your spaces yet.")
        await check("passkey-no-key", .aqua, buttons: ["Unlock from another device", "Use your phrase or another way"])
        XCTAssertEqual(opened, [], "the browser can't open it either")
    }

    func testAPasskeyWhoseKeyDoesntOpenHereSignsInAndTriesTheBrowser() async throws {
        let opened = try await signIn("key.wait", passkey: "credAAAAAAAAAAAAAAAA")
        XCTAssertEqual(opened.map(\.path), ["/restore"])
        XCTAssertTrue(model.sessionExists, "signed in, whatever the browser does")
        await see("Carry on in your browser, or choose another way.")
        await check("passkey-wrong-key", .aqua, buttons: ["Unlock from another device", "Use your phrase or another way"])
        await press("Use your phrase or another way")
        await see("Use your saved key")
        await see("It didn’t open them here. Try it where you saved it.")
        picture("passkey-tried-sheet-light")
        // Every key was tried, so starting fresh is offered, saying to look there
        // first. Return must not start it.
        await press("Start fresh")
        await see("If you can get to that browser or app, try there first.")
        picture("fresh-tried-light")
        for key in [keyDown("\r", 36), keyDown("\u{3}", 76)] { // Return and Enter
            window.attachedSheet?.performKeyEquivalent(with: key)
            window.attachedSheet?.sendEvent(key)
        }
        await pause(0.6)
        XCTAssertNil(window.attachedSheet?.attachedSheet, "Return doesn't open the phrase card")
        await see("Start fresh?")
        await press("Not now")
        await see("Use your saved key")
    }

    /// Started fresh somewhere else. The key opens the old list home still holds, so
    /// once the new one is unlocked its spaces are here too.
    func testAfterAFreshStartTheKeyBringsTheOldSpacesBack() async throws {
        HeldList.watch { [weak self] in _ = self?.app?.applyVault($0) }
        _ = try await signIn("fresh.wait", passkey: "credAAAAAAAAAAAAAAAA")
        await see("Your saved key signs you in, but it can’t open your spaces yet.")
        try await model.unlockWithPhrase("correct-horse-battery-staple-orbit-velvet-lantern", into: app)
        for _ in 0..<80 where app.instances.count < 2 { await pause(0.1) }
        XCTAssertEqual(Set(app.instances.map(\.groupName)), ["Book club", "The Commons"])
    }
}
