import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

// 🤖 The Mac approval window (mockup 12) over a stand-in for home's relay
// (FakeApprovalRelay, shared with ApprovalInboxTests): it takes nothing from
// what the person is doing, and only a deliberate press allows. Pressed and
// read the way VoiceOver does; keys go through the real panel.
@MainActor
final class ApprovalWindowTests: MacScreenTestCase {
    private var inbox: ApprovalInbox!
    private var approvals: MacApprovalWindow!
    private var typing: NSWindow!

    override func setUp() async throws {
        XCTAssertTrue(Bundle.main.bundleIdentifier?.hasSuffix(".feedtest") == true, "never over a real sign-in")
        Keychain.testItems = [:]
        let key = SymmetricKey(size: .bits256)
        HomeSessionStore.save(HomeSession(token: "token", credentialID: "x", dek: key))
        FakeApprovalRelay.reset(vault: try HomeVault.sealRawObject(["v": 1, "servers": []], keys: ["x": "x"], dek: key))
        URLProtocol.registerClass(FakeApprovalRelay.self)
        // Someone in the middle of a message.
        typing = NSWindow(contentRect: NSRect(x: -4000, y: 200, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        typing.isReleasedWhenClosed = false
        let box = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 60))
        typing.contentView?.addSubview(box)
        typing.makeKeyAndOrderFront(nil)
        typing.makeFirstResponder(box)
        inbox = ApprovalInbox(client: HomeClient(base: URL(string: "https://approvals.test")!),
                              approver: { "token" }, watchEvery: .milliseconds(50))
        approvals = MacApprovalWindow()
        approvals.watch(inbox)
    }

    override func tearDown() async throws {
        inbox.dismiss()
        approvals.panel?.close()
        typing.close()
        (inbox, approvals, typing, window) = (nil, nil, nil, nil)
        URLProtocol.unregisterClass(FakeApprovalRelay.self)
    }

    private func arrive(_ id: String = "one", label: String = "Eleven on iPhone", wrong: Bool = false) async {
        FakeApprovalRelay.ask(id, label: label, wrong: wrong)
        await inbox.checkInbox()
        await until { self.approvals.panel?.isVisible == true }
        window = approvals.panel
    }
    private func until(_ ok: () -> Bool, line: UInt = #line) async {
        for _ in 0..<100 where !ok() { await pause(0.05) }
        XCTAssertTrue(ok(), line: line)
    }
    /// The words on whatever has the keyboard's focus.
    private func selected() -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXFocusedUIElementAttribute as CFString, &v)
        return v.flatMap { v in items().first { CFEqual($0.element, v) }?.words } ?? ""
    }
    private func key(_ code: UInt16, _ chars: String) async {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            approvals.panel!.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: approvals.panel!.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!)
        }
        await pause(0.2)
    }

    func testItArrivesWithoutTakingTheKeyboard() async throws {
        let first = typing.firstResponder
        await arrive()
        await see("Code ")
        XCTAssertFalse(approvals.panel!.isKeyWindow, "typing still goes where it was going")
        XCTAssertTrue(typing.firstResponder === first)
        XCTAssertNil(typing.attachedSheet)
        XCTAssertFalse(approvals.panel!.isMainWindow)
    }

    func testOnlyTabThenSpaceAllowsFromTheKeyboard() async throws {
        await arrive()
        await see("Code ")
        await pause(1) // Allow counts by now
        approvals.open()
        await until { self.approvals.panel!.isKeyWindow }
        for _ in 0..<3 { await key(36, "\r"); await key(76, "\u{3}"); await key(49, " ") }
        XCTAssertEqual(inbox.state.phase, .comparing, "Return and Space do nothing until Tab")
        XCTAssertFalse(["Allow", "Not me"].contains(selected()), "nothing is selected until Tab: \(selected())")
        await key(48, "\t")
        XCTAssertEqual(selected(), "Allow", "Tab starts at the top")
        picture("approve-tab")
        await key(36, "\r")
        XCTAssertEqual(inbox.state.phase, .comparing, "Return never allows, even on the button")
        XCTAssertTrue(approvals.panel!.isKeyWindow, "another app took the keyboard: run this one by itself")
        await key(48, "\t")
        XCTAssertEqual(selected(), "Not me")
        await key(48, "\t")
        XCTAssertEqual(selected(), "Allow")
        await key(49, " ")
        await until { self.inbox.state.phase == .done }
    }

    func testAClickAnswersAndStillLeavesTheKeyboardAlone() async throws {
        await arrive()
        await see("Code ")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { // "Not me", the bottom button
            approvals.panel!.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: 170, y: 36), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: approvals.panel!.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!)
            await pause(0.1)
        }
        await until { self.inbox.state.phase == .declined }
        XCTAssertFalse(approvals.panel!.isKeyWindow)
    }

    func testEscapeAndTheRedButtonAreNotAnswers() async throws {
        await arrive()
        await see("Code ")
        let code = inbox.state.code
        approvals.open()
        await until { self.approvals.panel!.isKeyWindow }
        await key(53, "\u{1b}")
        await until { !self.approvals.panel!.isVisible }
        XCTAssertTrue(inbox.hasRequest, "the dot stays")
        approvals.open()
        await until { self.approvals.panel!.isVisible }
        approvals.panel!.performClose(nil)
        await until { !self.approvals.panel!.isVisible }
        XCTAssertEqual(inbox.state.phase, .comparing)
        XCTAssertEqual(inbox.state.code, code, "and the menu brings back the same code")
    }

    func testVoiceOverReadsTheCodeBeforeAllow() async throws {
        await arrive()
        await see("Code ")
        let order = items().map(\.words)
        func at(_ s: String) -> Int { order.firstIndex { $0.hasPrefix(s) } ?? -1 }
        let want = ["Let this iPhone open your spaces?", "Only allow it", "The iPhone should show", "Code ", "Allow", "Not me"].map(at)
        XCTAssertFalse(want.contains(-1), "\(order)")
        XCTAssertEqual(want, want.sorted(), "\(order)")
    }

    func testBehindOtherAppsItWaitsForYou() async throws {
        inbox.raisesItself = { false }
        inbox.onNewRequest = { [approvals] _ in approvals!.cameWhileAway() }
        FakeApprovalRelay.ask("one")
        await inbox.checkInbox()
        await pause(0.2)
        XCTAssertFalse(approvals.panel?.isVisible == true)
        XCTAssertTrue(inbox.hasRequest)
        approvals.cameBack()
        await until { self.approvals.panel?.isVisible == true }
        XCTAssertFalse(approvals.panel!.isKeyWindow)
    }

    func testEveryState() async throws {
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: look)
            defer { NSApp.appearance = nil }
            let n = look == .aqua ? "light" : "dark"
            func state(_ name: String, _ buttons: [String]) async {
                for b in buttons { await see(b) }
                await pause(0.3)
                let have = items().filter { $0.presses && !$0.words.isEmpty }.map(\.words)
                XCTAssertEqual(have, buttons, name)
                picture("approve-\(name)-\(n)")
            }
            FakeApprovalRelay.slow = true
            await arrive("one-\(n)")
            await see("Getting the code…")
            await state("asking", ["Not me"])
            FakeApprovalRelay.slow = false
            await see("Code ")
            await pause(0.9)
            await state("compare", ["Allow", "Not me"])
            FakeApprovalRelay.end("one-\(n)")
            await see("That request is no longer open.")
            await state("expired", ["Close"])
            FakeApprovalRelay.ask("two-\(n)", label: "Eleven on iPhone")
            await state("replaced", ["Show the new code", "Close"])
            await press("Show the new code")
            await see("Code ")
            await press("Not me")
            await state("no", ["Close"])
            await press("Close")
            await until { !self.approvals.panel!.isVisible }
            await pause(0.2)
            approvals.open()
            await state("none", ["Close"])
            approvals.panel!.close()
            await pause(0.2)
            await arrive("wrong-\(n)", wrong: true)
            await see("Don't allow this request")
            await state("refused", ["Close"])
            await press("Close")
            await pause(0.2)
            await arrive("last-\(n)")
            await see("Code ")
            await pause(0.9)
            await press("Allow")
            await see("That iPhone can open your spaces now.")
            await state("done", ["Close"])
            await until { !self.approvals.panel!.isVisible } // says it, then goes by itself
            await pause(0.2)
        }
    }

    // ---- where it goes (pure) ----

    func testItComesUpClearOfThePointerAndTheMessageBox() {
        let screen = NSRect(x: 0, y: 0, width: 1600, height: 1000), main = NSRect(x: 100, y: 100, width: 1200, height: 800)
        let size = MacApprovalWindow.size
        func place(_ x: CGFloat, _ y: CGFloat, _ main: NSRect?) -> NSRect {
            NSRect(origin: MacApprovalWindow.place(size, beside: main, on: screen, pointer: NSPoint(x: x, y: y)), size: size)
        }
        let usual = place(300, 150, main)
        XCTAssertTrue(main.contains(usual))
        XCTAssertGreaterThan(usual.minX, main.midX, "the right, over the chat")
        XCTAssertGreaterThanOrEqual(usual.minY, main.minY + 120, "clear of the message box")
        XCTAssertFalse(place(usual.midX, usual.midY, main).contains(NSPoint(x: usual.midX, y: usual.midY)), "never under the pointer")
        XCTAssertTrue(screen.contains(place(0, 0, nil)), "no window open")
        XCTAssertTrue(screen.contains(place(0, 0, NSRect(x: 1500, y: -300, width: 900, height: 700))), "hanging off the screen")
        XCTAssertTrue(screen.contains(place(0, 0, NSRect(x: 0, y: 0, width: 300, height: 300))), "a tiny window")
    }
}
