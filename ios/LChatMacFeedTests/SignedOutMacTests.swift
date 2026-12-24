import AppKit
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

// 🤖 The Mac's own chat pane over a real space (tools/test-space.mjs) that has
// signed the person out: told so once, in place of the message box, and only
// when their list has been read and holds no way back.
@MainActor
final class SignedOutMacTests: MacScreenTestCase {
    private var app: MacAppState!, live: MacSpaceLive!

    override func setUp() async throws {
        try XCTSkipIf(HomeBase.url == HomeBase.production, "Run ./tools/dev test locked mac.")
        Keychain.testItems = [:]
    }
    override func tearDown() async throws {
        live?.stop()
        window?.close()
        (window, app, live) = (nil, nil, nil)
    }

    @discardableResult
    private func space(_ does: String = "") async throws -> Data {
        var ask = URLRequest(url: HomeBase.url.appending(path: "/test/space" + does))
        ask.httpMethod = "POST"
        let (data, reply) = try await URLSession.shared.data(for: ask)
        XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, 200, does)
        return data
    }

    private func open(_ look: NSAppearance.Name) async throws -> SavedInstance {
        let sam = try JSONDecoder().decode(SavedInstance.self, from: try await space())
        app = MacAppState()
        app.rekey([sam])
        live = app.spaceLives.live(for: sam)
        window = NSWindow(contentRect: NSRect(x: -4000, y: 200, width: 900, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Choir"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: look)
        window.contentView = NSHostingView(rootView: NativeChatView(instance: sam, live: live).environmentObject(app))
        window.orderBack(nil)
        await see("Rehearsal at seven") // the last chat with news opens by itself
        await pause(1)
        return sam
    }
    private func box(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable { return text }
        return view.subviews.lazy.compactMap { self.box(in: $0) }.first
    }
    private var boxes: Int { items().filter { $0.role == kAXTextAreaRole }.count }
    private var told: Int { items().filter { $0.words == SignedOutLine.text }.count }

    func testToldOnceInPlaceOfTheMessageBox() async throws {
        for (look, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let sam = try await open(look)
            XCTAssertEqual([boxes, told], [1, 0])
            box(in: window.contentView!)?.insertText("Who has the keys?", replacementRange: NSRange(location: 0, length: 0))
            await pause(0.3)
            try await space("/remove")
            try await space("/up")
            for _ in 0..<200 where !SpaceKeys.isRefused(sam.deviceToken) { await pause(0.1) }
            XCTAssertTrue(SpaceKeys.isRefused(sam.deviceToken))
            await pause(0.5)
            XCTAssertEqual([boxes, told], [1, 0], "the list hasn't been read, so there may be a way back in")

            await app.rescueSpaces(from: [], removed: nil).value
            await see(SignedOutLine.text)
            XCTAssertEqual([boxes, told], [0, 1])
            await live.store.refresh() // everything it asks is refused
            await see("Rehearsal at seven")
            await see("Ada")
            await see("Rota")
            let chat = try XCTUnwrap(live.store.threads.first { $0.title == "Basses" })
            XCTAssertEqual(ComposerDraftStore.shared.draft(instance: sam.id, thread: chat.id, keyB64: chat.threadKeyB64)?.text,
                           "Who has the keys?", "what they were typing is kept")
            picture("space-signed-out-\(name)")
            try await tearDown()
        }
    }
}
