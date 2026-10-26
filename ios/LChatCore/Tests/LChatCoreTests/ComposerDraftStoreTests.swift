import XCTest
@testable import LChatCore

// 🤖 The per-thread composer draft park: what goes in comes back for the
// same thread only, styled runs and ready attachments survive (rendering
// attributes don't), an empty or stale editor snapshot never wins over the
// binding — and on disk it survives a restart sealed under the thread key,
// unreadable without it.
@MainActor
final class ComposerDraftStoreTests: XCTestCase {
    private let bold = InlineStyle(bold: true)
    private let key = Data(repeating: 7, count: 32).base64urlEncodedString()
    private let otherKey = Data(repeating: 9, count: 32).base64urlEncodedString()
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func styled(_ parts: [(String, InlineStyle)]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (text, style) in parts {
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: "render-only"]
            if !style.isPlain { attrs[.composerStyle] = ComposerStyleAttr(style) }
            out.append(NSAttributedString(string: text, attributes: attrs))
        }
        return out
    }

    private let photo = Attachment(id: "blob1", name: "a.jpg", type: "image/jpeg", w: 10, h: 20)

    func testRoundTripsPerThread() {
        let store = ComposerDraftStore(directory: nil)
        store.save(text: "hello", rich: nil, instance: "i", thread: "a", keyB64: key)
        XCTAssertEqual(store.draft(instance: "i", thread: "a", keyB64: key)?.text, "hello")
        XCTAssertNil(store.draft(instance: "i", thread: "b", keyB64: key))
        XCTAssertNil(store.draft(instance: "j", thread: "a", keyB64: key))
    }

    func testStyledRunsSurviveRenderingDoesNot() {
        let store = ComposerDraftStore(directory: nil)
        store.save(text: "hi there", rich: styled([("hi ", .plain), ("there", bold)]),
                   instance: "i", thread: "a", keyB64: key)
        let back = store.draft(instance: "i", thread: "a", keyB64: key)!.rich
        XCTAssertEqual(composerMarkdown(of: back), "hi **there**")
        back.enumerateAttributes(in: NSRange(location: 0, length: back.length)) { attrs, _, _ in
            XCTAssertNil(attrs[.foregroundColor])
        }
    }

    func testStaleSnapshotFallsBackToText() {
        // The binding moved on (an external set) before the editor caught up.
        let store = ComposerDraftStore(directory: nil)
        store.save(text: "new", rich: styled([("old", bold)]), instance: "i", thread: "a", keyB64: key)
        let back = store.draft(instance: "i", thread: "a", keyB64: key)!
        XCTAssertEqual(composerMarkdown(of: back.rich), "new")
    }

    func testAttachmentsAloneAreADraft() {
        let store = ComposerDraftStore(directory: nil)
        store.save(text: "", rich: nil, attachments: [photo], instance: "i", thread: "a", keyB64: key)
        XCTAssertEqual(store.draft(instance: "i", thread: "a", keyB64: key)?.attachments, [photo])
    }

    func testEmptyForgets() {
        let store = ComposerDraftStore(directory: nil)
        store.save(text: "x", rich: nil, attachments: [photo], instance: "i", thread: "a", keyB64: key)
        store.save(text: "", rich: nil, attachments: [], instance: "i", thread: "a", keyB64: key)
        XCTAssertNil(store.draft(instance: "i", thread: "a", keyB64: key))
    }

    func testSurvivesARestartSealed() throws {
        let first = ComposerDraftStore(directory: dir)
        first.save(text: "hi there", rich: styled([("hi ", .plain), ("there", bold)]),
                   attachments: [photo], instance: "https://x.example", thread: "a", keyB64: key)
        first.flush()

        // Nothing readable on disk.
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let raw = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertFalse(raw.contains("there"))
        XCTAssertFalse(raw.contains("blob1"))

        // A fresh process: the same draft, styled, with its photo.
        let second = ComposerDraftStore(directory: dir)
        let back = try XCTUnwrap(second.draft(instance: "https://x.example", thread: "a", keyB64: key))
        XCTAssertEqual(composerMarkdown(of: back.rich), "hi **there**")
        XCTAssertEqual(back.attachments, [photo])

        // The wrong key opens nothing.
        let third = ComposerDraftStore(directory: dir)
        XCTAssertNil(third.draft(instance: "https://x.example", thread: "a", keyB64: otherKey))
    }

    func testRemovalReachesDisk() {
        let first = ComposerDraftStore(directory: dir)
        first.save(text: "a", rich: nil, instance: "i", thread: "a", keyB64: key)
        first.save(text: "b", rich: nil, instance: "i", thread: "b", keyB64: key)
        first.flush()
        first.remove(instance: "i", thread: "a")
        first.flush()
        let second = ComposerDraftStore(directory: dir)
        XCTAssertNil(second.draft(instance: "i", thread: "a", keyB64: key))
        XCTAssertEqual(second.draft(instance: "i", thread: "b", keyB64: key)?.text, "b")

        second.removeAll(instance: "i")
        second.flush()
        XCTAssertNil(ComposerDraftStore(directory: dir).draft(instance: "i", thread: "b", keyB64: key))
    }
}
