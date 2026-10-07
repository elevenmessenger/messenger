import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 A half-typed draft survives leaving the chat. The container gives each
// thread its own NativeFeedView (identity by thread id), so a switch away
// and back is an unmount and a fresh mount — exactly what these tests do —
// and the composer's own state dies in between. ComposerDraftStore is what
// carries the text, and its styled runs, across.
@MainActor
final class ComposerDraftTests: MacFeedTestCase {
    private let inst = SavedInstance(origin: "https://example.invalid", deviceToken: "tok",
                                     screenName: "Paul", userPub: "", userPriv: "")

    override func setUp() {
        super.setUp()
        for t in ["t1", "t2"] { ComposerDraftStore.shared.remove(instance: inst.id, thread: t) }
    }

    override func tearDown() {
        for t in ["t1", "t2"] { ComposerDraftStore.shared.remove(instance: inst.id, thread: t) }
        super.tearDown()
    }

    private func composer() -> NSTextView? {
        func walk(_ v: NSView) -> NSTextView? {
            if let tv = v as? NSTextView, tv.isEditable { return tv }
            for s in v.subviews { if let hit = walk(s) { return hit } }
            return nil
        }
        return window?.contentView.flatMap(walk)
    }

    // Character by character, like typing — so format-as-you-type fires.
    private func type(_ s: String, into tv: NSTextView) {
        for ch in s {
            tv.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        pump(0.2)
    }

    private func otherThread() -> (ChatFeedModel, ChatThread) {
        let thread = ChatThread(id: "t2", kind: "dm", title: "Someone else",
                                preview: "", lastAt: 0, unread: false,
                                pinned: false, hidden: false,
                                members: [], threadKeyB64: "")
        let model = ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
        model._testInject(messages: history())
        return (model, thread)
    }

    func testDraftComesBackStyledAfterSwitchingAway() throws {
        let (model, thread) = makeModel(history())
        _ = mount(model, thread, instance: inst)
        let field = try XCTUnwrap(composer())
        type("hi **there**", into: field)
        XCTAssertEqual(field.string, "hi there", "format-as-you-type should have eaten the markers")

        // Away to another chat: its composer is its own, and empty.
        retireWindow()
        let (other, otherThread) = otherThread()
        _ = mount(other, otherThread, instance: inst)
        XCTAssertEqual(try XCTUnwrap(composer()).string, "")

        // And back.
        retireWindow()
        _ = mount(model, thread, instance: inst)
        let back = try XCTUnwrap(composer())
        XCTAssertEqual(back.string, "hi there")
        let storage = try XCTUnwrap(back.textStorage)
        XCTAssertEqual(composerMarkdown(of: storage), "hi **there**", "the bold run didn't survive")
    }

    func testClearedDraftStaysCleared() throws {
        let (model, thread) = makeModel(history())
        _ = mount(model, thread, instance: inst)
        let field = try XCTUnwrap(composer())
        type("never mind", into: field)
        field.selectAll(nil)
        field.deleteBackward(nil)
        pump(0.2)
        retireWindow()
        _ = mount(model, thread, instance: inst)
        XCTAssertEqual(try XCTUnwrap(composer()).string, "")
    }
}
