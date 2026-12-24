import AppKit
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

// 🤖 Signing out of a Mac that holds a key the account doesn't have: Settings'
// own row over tools/fake-home.mjs. Never as far as the wipe, which would take
// the test host's own things with it and start it again. SignOutUITests goes
// all the way, on the iPhone.
@MainActor
final class SignOutMacTests: MacScreenTestCase {
    private var app: MacAppState!, model: MacHomeSignIn!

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
    }

    private func open(_ account: String, _ names: [String], pub: String = "mac-pub", _ look: NSAppearance.Name = .aqua) async throws {
        try await tearDown()
        Keychain.testItems = [:]
        HomeSessionStore.save(HomeSession(token: account + ".wait", credentialID: "x", dek: .init(data: Data(count: 32))))
        app = MacAppState()
        app.rekey(names.map {
            SavedInstance(origin: "https://\($0.lowercased().replacingOccurrences(of: " ", with: "-")).invalid", deviceToken: "mac-token",
                          screenName: "Sam", userPub: pub, userPriv: "mac-priv", groupName: $0, addedAt: 1)
        })
        model = MacHomeSignIn()
        // As the app does when it opens. Not the app's own way: that also writes
        // the spaces to a file, whoever's running it.
        let list = await HomeSync.pull(minInterval: 0)
        XCTAssertEqual(list?.servers.count, names.count)
        SpaceKeys.update { $0.saw(list ?? .init(servers: [])) }
        window = NSWindow(contentRect: NSRect(x: -4000, y: 200, width: 560, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: look)
        window.contentView = NSHostingView(rootView: Form { HomeSignInSection(model: model) }.formStyle(.grouped).environmentObject(app))
        window.orderBack(nil)
        await press("Sign Out…")
    }

    /// The question closes under the press, which then reports an error.
    private func cancel(line: UInt = #line) async {
        guard let b = items().first(where: { $0.presses && $0.words == "Cancel" }) else { return XCTFail("no Cancel", line: line) }
        AXUIElementPerformAction(b.element, kAXPressAction as CFString)
        await pause(0.6)
        XCTAssertNil(window.attachedSheet, "still asking", line: line)
    }

    func testItSaysWhichKeysArentSaved() async throws {
        for (look, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            try await open("one", ["Choir"], look)
            await see("This Mac’s key to Choir isn’t saved")
            await see("Your account has a different key to Choir. If you sign out, this Mac’s key is removed")
            await see("Sign out anyway")
            picture("signout-one-\(name)")
            try await open("many", ["Choir", "Rowing", "Book club"], look)
            await see("This Mac’s keys to 3 spaces aren’t saved")
            picture("signout-many-\(name)")
            await cancel()
            XCTAssertNil(model.keysLost)
            XCTAssertNotNil(HomeSessionStore.load())
        }
    }

    func testASavedKeyGetsTheUsualQuestion() async throws {
        try await open("one", ["Choir"], pub: "list-pub")
        await see("Sign Out & Clear This Mac")
        XCTAssertNil(model.keysLost)
    }

    /// The other order: this Mac was the only way in, so that was asked first.
    func testTheKeysAreAskedAboutAfterTheSaveToo() async throws {
        try await open("one", ["Choir"])
        await cancel()
        await model.signOut(from: app)
        XCTAssertEqual(model.keysLost?.names, ["Choir"])
        XCTAssertNil(model.unsavedSignOut)
        XCTAssertNotNil(HomeSessionStore.load(), "nothing is wiped before they answer")
    }
}
