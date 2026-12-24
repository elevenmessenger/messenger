import AppKit
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

// 🤖 "Fix this" in the Mac's Ways to unlock (mockup 13), over tools/fake-home.mjs:
// KeyFixUITests is the iPhone's. The key is made up (HomeAuth.testAnswer).
@MainActor
final class KeyFixMacTests: MacScreenTestCase {
    private let key = String(repeating: "A", count: 43)

    override func setUp() async throws {
        try XCTSkipIf(HomeBase.url == HomeBase.production, "Run ./tools/dev test locked mac.")
        XCTAssertTrue(Bundle.main.bundleIdentifier?.hasSuffix(".feedtest") == true, "never over a real sign-in")
        Keychain.testItems = [:]
        var end = URLRequest(url: HomeBase.url.appending(path: "/test/end")) // what an earlier test saved
        end.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: end)
    }

    override func tearDown() async throws {
        if let sheet = window?.attachedSheet { window.endSheet(sheet) }
        window?.close()
        window = nil
        HomeAuth.testAnswer = nil
        if Keychain.testItems != nil { HomeSessionStore.clear() }
    }

    private func open(_ token: String = "signs.wait", derives: String? = nil, _ look: NSAppearance.Name = .aqua) async {
        HomeSessionStore.save(HomeSession(token: token, credentialID: "", dek: .init(data: Data(count: 32))))
        HomeAuth.testAnswer = "\(token)/fix/\(derives ?? key)"
        window = NSWindow(contentRect: NSRect(x: -4000, y: 200, width: 480, height: 560),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Ways to unlock"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: look)
        let doors = PhraseConfirmDoors(passkeyAnchor: { [weak self] in self?.window }, apple: .none, deviceNoun: "Mac")
        window.contentView = NSHostingView(rootView: MacWaysToUnlockSheet(doors: doors, onSignOutHere: {})
            .background(Color(nsColor: .windowBackgroundColor)))
        window.orderBack(nil)
        await see("Fix this: 1Password")
    }

    private func everyState(_ look: NSAppearance.Name) async throws {
        let name = look == .aqua ? "light" : "dark"
        await open(look)
        await see("Signs you in, but can't unlock")
        picture("ways-fix-\(name)")
        await press("Fix this: 1Password")
        await see("Let this key open your spaces")
        picture("keyfix-\(name)")
        await press("Use this key")
        await see("Done. This key can open your spaces now.")
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(items().contains { $0.words.contains("Fix this") })
        picture("ways-fixed-\(name)")
    }
    private func open(_ look: NSAppearance.Name) async { await open("signs.wait", derives: nil, look) }

    func testEveryState() async throws { try await everyState(.aqua) }
    func testEveryStateInTheDark() async throws { try await everyState(.darkAqua) }

    func testASaveThatFailedIsTriedAgainWithoutTheKey() async {
        await open("signs.nosave")
        await press("Fix this: 1Password")
        await press("Use this key")
        await see("That didn’t save, so nothing has changed.")
        picture("keyfix-failed-light")
        HomeAuth.testAnswer = "x" // asking again would fail
        await press("Try again")
        await see("Done. This key can open your spaces now.")
    }

    func testAKeyThatCantUnlockLeadsToThePhrase() async {
        await open(derives: "")
        await press("Fix this: 1Password")
        await press("Use this key")
        await see("Make a phrase to do that.")
        picture("keyfix-cant-light")
        await press("Make a phrase")
        await see("Confirm it’s you")
    }

    func testReturnUsesTheKeyAndEscapePutsItAway() async {
        await open()
        await press("Fix this: 1Password")
        window.attachedSheet?.performKeyEquivalent(with: keyDown("\u{1b}", 53))
        await pause(0.8)
        XCTAssertNil(window.attachedSheet)
        await see("Fix this: 1Password")
        await press("Fix this: 1Password")
        window.attachedSheet?.performKeyEquivalent(with: keyDown("\r", 36))
        await see("Done. This key can open your spaces now.")
    }
    private func keyDown(_ c: String, _ code: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.attachedSheet?.windowNumber ?? 0,
                         context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!
    }
}
