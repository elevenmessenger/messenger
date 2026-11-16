import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 Every row is exactly as tall as what it draws. Every kind of message in
// one fixture: a cell shorter than its row's own SwiftUI content is a clipped
// row (Paul's cut-off link card, 2026-11-05 — a fixture of plain text could
// never have caught it), and a taller one is a gap. Until the SwiftUI stack
// was deleted this compared the table's heights with the stack's; now each
// row's live content is the reference — what its hosted view wants at the
// cell's width, read off the row as it's on screen. Seen red (2026-11-09):
// with a cached card left out of the measure (peekUnfurl nil) and rows'
// height reports ignored, the link row came back "clipped — cell 45.0,
// content 278.0".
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

    private func tableHeights(width: CGFloat = 520) -> (heights: [Int64: CGFloat], model: ChatFeedModel, sv: NSScrollView) {
        FeedTableCoordinator._testForgetHeights()
        let (model, thread) = seededModel()
        let sv = mount(model, thread, width: width)
        pump(0.5)
        let t = sv.documentView as! NSTableView
        var heights: [Int64: CGFloat] = [:]
        for (i, m) in model.feedMessages.enumerated() { heights[m.id] = t.rect(ofRow: i).height }
        return (heights, model, sv)
    }

    // The rows on screen whose cell height isn't what their hosted SwiftUI
    // content wants at the cell's width (its ideal height — the rows are
    // fixedSize vertically, so that is what they draw). Asked of the LIVE
    // host, so whatever arrived after the first measure (a card, a photo's
    // size) is in it.
    private func misfits(_ t: NSTableView, rows: Range<Int>, label: (Int) -> String) -> [String] {
        var out: [String] = []
        for row in rows where t.rows(in: t.visibleRect).contains(row) {
            guard let cell = t.view(atColumn: 0, row: row, makeIfNecessary: false),
                  let host = cell.subviews.first?.nextResponder as? NSHostingController<AnyView> else {
                out.append("\(label(row)): no hosted row")
                continue
            }
            let width = cell.bounds.width
            let wants = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
            let has = t.rect(ofRow: row).height
            if has < wants - 0.5 {
                out.append("\(label(row)): clipped — cell \(has), content \(wants)")
            } else if has > ceil(wants) + 1.5 {
                out.append("\(label(row)): gap — cell \(has), content \(wants)")
            }
        }
        return out
    }

    // Walks the whole chat top to bottom, checking every row while it's on
    // screen.
    private func everyRowFits(width: CGFloat = 520, _ label: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let (_, model, sv) = tableHeights(width: width)
        guard let t = sv.documentView as? NSTableView else { return XCTFail("no table", file: file, line: line) }
        let messages = model.feedMessages
        XCTAssertGreaterThan(messages.count, 10, file: file, line: line)
        let name: (Int) -> String = { i in
            i < messages.count ? "\(messages[i].id) '\(messages[i].text.prefix(24))'" : "row \(i)"
        }
        var checked = Set<Int>(), problems = Set<String>()
        scrollUp(sv, by: offset(sv) + 1_000)
        pump(0.3)
        while true {
            let visible = t.rows(in: t.visibleRect)
            checked.formUnion(visible.lowerBound..<visible.upperBound)
            problems.formUnion(misfits(t, rows: 0..<messages.count, label: name))
            let before = offset(sv)
            guard before < endOffset(sv) - 1 else { break }
            scrollUp(sv, by: -sv.contentView.bounds.height * 0.6)
            pump(0.25)
            if offset(sv) <= before + 0.5 { break }
        }
        XCTAssertTrue(checked.isSuperset(of: 0..<messages.count),
                      "\(label): only \(checked.count) of \(messages.count) rows came on screen", file: file, line: line)
        XCTAssertEqual(problems.sorted(), [], label, file: file, line: line)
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

    func testEveryKindOfMessageFitsItsRow() { everyRowFits("classic") }
    func testEveryRowFitsInANarrowWindow() { everyRowFits(width: 340, "narrow") }
    func testEveryRowFitsUnderGather() { withTheme("gather") { everyRowFits("gather") } }
    func testEveryRowFitsUnderGatherInANarrowWindow() {
        withTheme("gather") { everyRowFits(width: 340, "gather narrow") }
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
        XCTAssertEqual(misfits(t, rows: row..<(row + 1), label: { _ in "the link row" }), [])
        XCTAssertEqual(offset(sv), endOffset(sv), accuracy: 2)
    }

    // The arrival gate for building once: one new message, one SwiftUI host.
    func testAnArrivalBuildsItsBubbleOnce() {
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
    // step costs the rows on screen — a divider drag must not cost the table a
    // re-measure per point.
    func testResizingDoesNotReMeasureTheHistory() {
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

    // Messages scroll beneath the header and composer.
    func testTheTableRunsBeneathTheComposer() {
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
    // will appear. (Before, a long bubble filled it and a reveal had to narrow
    // it, re-wrapping every row on every frame.)
    private func gutterIsEmpty() -> Bool {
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

    func testLongBubblesLeaveTheGutterFree() {
        XCTAssertTrue(gutterIsEmpty(), "a bubble runs into the times gutter")
    }

    // ---- VoiceOver ---------------------------------------------------------------

    // SwiftUI only builds its accessibility tree for a real assistive client,
    // and the harness can't see it (NSHostingView reports one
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
