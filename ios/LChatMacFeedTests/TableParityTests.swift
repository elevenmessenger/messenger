import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 The table and the stack draw the same chat the same size. Every kind of
// message in one fixture, mounted in each container: a row the table measures
// differently from what ships is a clipped or gappy row (Paul's cut-off link
// card, 2026-11-05 — a fixture of plain text could never have caught it).
@MainActor
final class TableParityTests: MacFeedTestCase {

    private let link = URL(string: "https://example.invalid/story")!

    private func kitchenSink() -> [ChatFeedModel.Message] {
        var rows: [ChatFeedModel.Message] = []
        func add(_ text: String, mine: Bool = false, _ edit: (inout ChatFeedModel.Message) -> Void = { _ in }) {
            var m = message(1_000 + Int64(rows.count), text, mine: mine)
            edit(&m)
            rows.append(m)
        }
        add("A plain message")
        add("Your own message", mine: true)
        add(wall(lines: 6))
        add(wall(lines: 6), mine: true)
        add("A reply") { $0.reply = ReplyRef(id: 1_000, name: "Bo", snippet: "A plain message") }
        add("With reactions") {
            $0.reactions = [Reaction(emoji: "👍", count: 2, mine: true), Reaction(emoji: "🎉", count: 1, mine: false)]
        }
        add("```\nlet code = true\nlet more = code\n```")
        add("- one\n- two\n\n> and a quote\n\n**bold** and `code` and *italic*")
        add("See \(link.absoluteString) for the story")
        add("A photo") {
            $0.attachments = [Attachment(id: "img", name: "a.jpg", type: "image/jpeg", w: 1200, h: 800)]
        }
        add("") { $0.attachments = [Attachment(id: "img2", name: "b.jpg", type: "image/jpeg", w: 800, h: 1200)] }
        add("A clip") {
            $0.attachments = [Attachment(id: "vid", name: "c.mp4", type: "video/mp4", w: 1280, h: 720, dur: 12)]
        }
        add("A file") { $0.attachments = [Attachment(id: "doc", name: "d.pdf", type: "application/pdf", size: 12_345)] }
        add("waves") { $0.action = true }
        add("Has a thread") { $0.replyCount = 2 }
        add("Edited") { $0.edited = true }
        // A day later: a separator above it.
        var later = message(1_000 + Int64(rows.count), "The next day")
        later.at += 90_000
        rows.append(later)
        add("After the separator") { $0.at = later.at + 60 }
        return rows
    }

    // A model whose link card is already in its cache, as on a revisit.
    private func seededModel() -> (ChatFeedModel, ChatThread) {
        let (model, thread) = makeModel(kitchenSink())
        model._testUnfurlFetch = { url in
            LinkPreview(url: url, title: "A story worth reading",
                        description: "Three paragraphs of standfirst that wrap under the title.",
                        imageURL: URL(string: "https://example.invalid/story.jpg"))
        }
        let done = expectation(description: "card cached")
        let url = link
        Task { @MainActor in _ = await model.unfurl(url); done.fulfill() }
        wait(for: [done], timeout: 5)
        return (model, thread)
    }

    private func stackHeights(width: CGFloat = 520) -> [Int64: CGFloat] {
        NativeFeedView._testForceTable = false
        defer { NativeFeedView._testForceTable = nil }
        let (model, thread) = seededModel()
        _ = mount(model, thread, width: width)
        pump(0.5)
        let rows = NativeFeedView._testStackRows?() ?? [:]
        retireWindow()
        return rows.mapValues(\.height)
    }

    private func tableHeights(width: CGFloat = 520) -> (heights: [Int64: CGFloat], model: ChatFeedModel, sv: NSScrollView) {
        NativeFeedView._testForceTable = true
        defer { NativeFeedView._testForceTable = nil }
        FeedTableCoordinator._testForgetHeights()
        let (model, thread) = seededModel()
        let sv = mount(model, thread, width: width)
        pump(0.5)
        let t = sv.documentView as! NSTableView
        var heights: [Int64: CGFloat] = [:]
        for (i, m) in model.feedMessages.enumerated() { heights[m.id] = t.rect(ofRow: i).height }
        return (heights, model, sv)
    }

    private func compareBothLists(width: CGFloat = 520, _ label: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let stack = stackHeights(width: width)
        XCTAssertGreaterThan(stack.count, 10, "\(label): the stack reported its rows", file: file, line: line)
        let (table, model, _) = tableHeights(width: width)
        var mismatches: [String] = []
        for m in model.feedMessages {
            guard let s = stack[m.id], let t = table[m.id] else {
                mismatches.append("\(m.id) missing (stack \(stack[m.id] ?? -1), table \(table[m.id] ?? -1))")
                continue
            }
            if abs(s - t) > 1.5 {
                mismatches.append("\(m.id) '\(m.text.prefix(24))': stack \(s), table \(t)")
            }
        }
        XCTAssertEqual(mismatches, [], label, file: file, line: line)
        retireWindow()
    }

    private func withTheme(_ name: String, _ body: () -> Void) {
        let saved = UserDefaults.standard.object(forKey: "nativeTheme")
        UserDefaults.standard.set(name, forKey: "nativeTheme")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "nativeTheme") }
            else { UserDefaults.standard.removeObject(forKey: "nativeTheme") }
        }
        body()
    }

    func testEveryKindOfMessageIsTheSameSizeInBothLists() { compareBothLists("classic") }
    func testTheSameInANarrowWindow() { compareBothLists(width: 340, "narrow") }
    func testTheSameUnderGather() { withTheme("gather") { compareBothLists("gather") } }
    func testTheSameUnderGatherInANarrowWindow() {
        withTheme("gather") { compareBothLists(width: 340, "gather narrow") }
    }

    // What the off-screen measure says IS what the row draws: nothing had to
    // correct itself once it was on screen (a cached card included).
    func testMeasuringMatchesWhatTheRowsDraw() {
        FeedTableCoordinator._testHeightCorrections = 0
        _ = tableHeights()
        XCTAssertEqual(FeedTableCoordinator._testHeightCorrections, 0,
                       "rows measured one height and drew another")
    }

    // A card that arrives after its row was drawn (the first time anyone sees
    // a link): the row grows to hold ALL of it, and a following reader stays
    // at the bottom. This is the screenshot: text and card cut off.
    func testACardArrivingLaterGrowsItsRowToFit() {
        NativeFeedView._testForceTable = true
        defer { NativeFeedView._testForceTable = nil }
        FeedTableCoordinator._testForgetHeights()
        let (model, thread) = makeModel(history())
        model._testUnfurlFetch = { url in
            try? await Task.sleep(nanoseconds: 150_000_000)
            return LinkPreview(url: url, title: "A story worth reading",
                               description: "Three paragraphs of standfirst that wrap under the title.",
                               imageURL: URL(string: "https://example.invalid/story.jpg"))
        }
        let sv = mount(model, thread)
        guard let t = sv.documentView as? NSTableView else { return XCTFail("no table") }
        model._testFoldLive(message(999, "See \(link.absoluteString) for the story"))
        pump(1.0)
        let row = model.feedMessages.count - 1
        // The card's image slot alone is 150pt, plus its text and the bubble.
        XCTAssertGreaterThan(t.rect(ofRow: row).height, 220, "the row holds the whole card")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // The arrival gate for building once: one new message, one SwiftUI host.
    func testAnArrivalBuildsItsBubbleOnce() {
        NativeFeedView._testForceTable = true
        defer { NativeFeedView._testForceTable = nil }
        FeedTableCoordinator._testForgetHeights()
        let (model, thread) = makeModel(history())
        _ = mount(model, thread)
        FeedTableCoordinator._testHostsBuilt = 0
        model._testFoldLive(message(999, "Built once"))
        pump(0.3)
        XCTAssertEqual(FeedTableCoordinator._testHostsBuilt, 1, "measured and drawn from one host")
    }

    // Text Size reaches the rows on screen, and they re-fit it.
    func testTextSizeResizesTheRows() {
        NativeFeedView._testForceTable = true
        defer { NativeFeedView._testForceTable = nil }
        FeedTableCoordinator._testForgetHeights()
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let before = sv.documentView?.frame.height ?? 0
        FeedTableCoordinator._testRowsMeasured = 0
        knobs.fontSize = 22
        pump(0.5)
        XCTAssertGreaterThan(sv.documentView?.frame.height ?? 0, before + 50, "bigger text, taller rows")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
        // Rows off screen keep their height until they draw: a size change
        // costs the rows you can see, not the whole loaded history.
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0)
        knobs.fontSize = 15
    }

    // A resize within one of the stage's 16pt steps re-measures nothing, and a
    // step costs the rows on screen — the stack only lays out its window, and a
    // divider drag must not cost the table a re-measure per point.
    func testResizingDoesNotReMeasureTheHistory() {
        NativeFeedView._testForceTable = true
        defer { NativeFeedView._testForceTable = nil }
        FeedTableCoordinator._testForgetHeights()
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread, width: 800)
        FeedTableCoordinator._testRowsMeasured = 0
        var frame = window!.frame
        frame.size.width -= 3
        window!.setFrame(frame, display: true)
        pump(0.2)
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0, "within a step")
        frame.size.width -= 60
        window!.setFrame(frame, display: true)
        pump(0.3)
        XCTAssertEqual(FeedTableCoordinator._testRowsMeasured, 0, "across steps: rows report, nothing re-measures")
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // Messages scroll beneath the header and composer, as on the stack.
    func testTheTableRunsBeneathTheComposer() {
        NativeFeedView._testForceTable = true
        defer { NativeFeedView._testForceTable = nil }
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        guard let root = window?.contentView else { return XCTFail("no window") }
        XCTAssertGreaterThan(sv.contentInsets.bottom, 30)
        XCTAssertEqual(sv.convert(sv.bounds, to: root).height, root.bounds.height, accuracy: 60,
                       "the scroll view spans the pane, not just the gap above the composer")
    }

    // ---- the times gutter: reserved, so nothing re-wraps ---------------------

    // The trailing gutter of a chat full of long bubbles from someone else,
    // read off the drawn pixels: nothing is painted in the column where a time
    // will appear, in either list. (Before, a long bubble filled it and a
    // reveal had to narrow it, re-wrapping every row on every frame.)
    private func gutterIsEmpty(table: Bool) -> Bool {
        NativeFeedView._testForceTable = table
        defer { NativeFeedView._testForceTable = nil }
        FeedTableCoordinator._testForgetHeights()
        let rows = (0..<30).map { i in message(2_000 + Int64(i), wall(lines: 6)) }
        let (model, thread) = makeModel(rows)
        let sv = mount(model, thread, width: 520)
        defer { retireWindow() }
        guard let root = window?.contentView else { return false }
        root.layoutSubtreeIfNeeded()
        let band = sv.convert(sv.bounds, to: root).insetBy(dx: 0, dy: 80)
        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return false }
        root.cacheDisplay(in: root.bounds, to: bitmap)
        // Stage edge = the row's 14pt padding in from the pane's right.
        let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
        let x = Int((root.bounds.width - 14 - NativeFeedView.timeGutter + 4) * scale)
        var colours = Set<String>()
        for y in stride(from: Int(band.minY * scale), to: Int(band.maxY * scale), by: 6) {
            guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            colours.insert(String(format: "%.2f %.2f %.2f", c.redComponent, c.greenComponent, c.blueComponent))
        }
        return colours.count == 1
    }

    func testLongBubblesLeaveTheGutterFreeInBothLists() {
        XCTAssertTrue(gutterIsEmpty(table: true), "a bubble runs into the table's times gutter")
        XCTAssertTrue(gutterIsEmpty(table: false), "a bubble runs into the stack's times gutter")
    }

    // Showing times on the STACK builds and lays out nothing either.
    func testShowingTimesReLaysNothingOnTheStack() {
        NativeFeedView._testForceTable = false
        defer { NativeFeedView._testForceTable = nil; FeedTimes.shared.shown = false }
        let (model, thread) = makeModel(history())
        let sv = mount(model, thread)
        let docH = sv.documentView?.frame.height ?? 0
        let before = offset(sv)
        NativeFeedView._testRowBodies = 0
        FeedTimes.shared.shown = true
        pump(0.3)
        XCTAssertEqual(NativeFeedView._testRowBodies, 0, "showing times rebuilt rows")
        XCTAssertEqual(sv.documentView?.frame.height ?? 0, docH, accuracy: 0.5, "showing times re-wrapped rows")
        XCTAssertEqual(offset(sv), before, accuracy: 0.5)
    }

    // ---- VoiceOver ---------------------------------------------------------------

    // SwiftUI only builds its accessibility tree for a real assistive client,
    // and the harness can't see it under either list (NSHostingView reports one
    // empty group), so reaching messages is a by-hand check. What's testable:
    // A space kept mounted behind the visible one (RootView's keep-alive) hides
    // its AppKit table: opacity alone leaves an AppKit view in the accessibility
    // tree and under the pointer, reading out a chat nobody's looking at.
    func testAHiddenPaneHidesItsTable() {
        let (model, thread) = makeModel(history())
        let app = MacAppState()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: false, roster: [],
                                  instance: nil, app: app, mentionAvatar: { _ in nil })
            .environmentObject(app)
        let host = NSHostingView(rootView: feed)
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 520, height: 640),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.8)
        let table = Self.feedScrollView(in: host)
        XCTAssertTrue(table is FeedScrollView, "the table is what's mounted")
        XCTAssertEqual(table?.isHidden, true)
    }

    // ---- the wave ---------------------------------------------------------------

    // A jump to a row on screen waves it, in the table (a fresh host's keyframe
    // animator has to catch the tick): the drawn pixels move mid-wave and come
    // back when it ends, and the transcript itself doesn't.
    func testAJumpWavesTheRow() {
        let (model, thread) = makeModel(history())
        let app = MacAppState()
        let sv = mount(model, thread, app: app)
        guard let root = window?.contentView, let target = model.feedMessages.dropLast(2).last else {
            return XCTFail("no window")
        }
        func pixels() -> Data? {
            root.layoutSubtreeIfNeeded()
            guard let b = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return nil }
            root.cacheDisplay(in: root.bounds, to: b)
            return b.representation(using: .png, properties: [:])
        }
        let still = pixels(), before = offset(sv)
        app.nativeJump = .init(thread: thread.id, message: target.id)
        var moved = false
        let until = Date().addingTimeInterval(0.8)
        while Date() < until {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.03))
            if pixels() != still { moved = true }
        }
        XCTAssertTrue(moved, "the row never waved")
        pump(0.6)
        XCTAssertEqual(pixels(), still, "the wave finished where it started")
        XCTAssertEqual(offset(sv), before, accuracy: 0.5, "a row already in view doesn't move the feed")
    }

    // ---- a row scrolled away comes back as it was -----------------------------

    // Scrolling away and back reuses the rows' hosts: nothing rebuilt, and what
    // they held (a loaded image, a text selection) is still in them.
    func testScrollingAwayAndBackRebuildsNothing() {
        NativeFeedView._testForceTable = true
        let rows = (0..<200).map { i in message(3_000 + Int64(i), "Message \(i)") }
        let (model, thread) = makeModel(rows)
        let sv = mount(model, thread)
        let bottom = offset(sv)
        scrollUp(sv, by: 700)
        pump(0.2)
        FeedTableCoordinator._testHostsBuilt = 0
        var origin = sv.contentView.bounds.origin
        origin.y = bottom
        sv.contentView.scroll(to: origin)
        sv.reflectScrolledClipView(sv.contentView)
        pump(0.2)
        XCTAssertEqual(FeedTableCoordinator._testHostsBuilt, 0, "the rows came back from the pool")
    }
}
