import AppKit
import LChatCore
import os
import SwiftUI

// 🤖 The Mac transcript's container (docs/feed-engine-spec.md § Containers):
// an NSScrollView + view-based NSTableView whose cells host SwiftUI rows.
//
// Why AppKit: the SwiftUI stack the feed used before only knew where its rows
// were after it had laid them out, so landing at the bottom was scroll → check
// → retry (its pin loops, since deleted), and every arrival laid out the
// whole render window. A table asks for exactly the rows
// on screen, knows every row's height up front (measured once, cached), and
// lets an insert and the scroll that follows it happen in one pass.
//
// The contract, each pinned by FeedTableTests:
//   • Rows are identified by `Item.id` — Message.viewID, which never changes
//     for a row's life. `Item.key` describes what the row DRAWS; a changed key
//     re-measures and redraws that one row and nothing else.
//   • Following the newest row is STATE (`isFollowing`), set by the reader's
//     own scrolling. While following, a tail insert and the scroll to it are
//     one transaction. While not, nothing the data does moves the reader:
//     appends, prepends and re-measures all keep the top visible row where
//     it was.

struct FeedTableItem: Equatable {
    let id: Int64          // Message.viewID
    let key: FeedTableKey  // what the row draws — changes re-measure the row
    init<K: Equatable>(id: Int64, key: K) {
        self.id = id
        self.key = FeedTableKey(key)
    }
}

/// Any Equatable value, compared by value — so a container can describe a
/// row with whatever it already has (NativeFeedView's FeedRowKey holds the
/// whole Message, which isn't Hashable).
///
/// The value lives in a box, and two keys holding the SAME box are equal
/// without asking the value: a container that keeps its built keys between
/// publishes (FeedTableRows) makes every unchanged row a pointer compare.
/// Comparing by value goes through a dynamic cast — the dominant cost of an
/// arrival in a long chat before the box (profiled 2026-11-05).
struct FeedTableKey: Equatable {
    private final class Box {
        let value: Any
        let equals: (Any) -> Bool
        init<K: Equatable>(_ value: K) {
            self.value = value
            self.equals = { ($0 as? K) == value }
        }
    }
    private let box: Box
    init<K: Equatable>(_ value: K) { box = Box(value) }
    static func == (a: FeedTableKey, b: FeedTableKey) -> Bool {
        a.box === b.box || a.box.equals(b.box.value)
    }
}

/// The container side of the feed change log (ChatFeedModel+FeedChanges):
/// the table's items, kept between publishes and patched with what the model
/// says changed — so an arrival builds one row's key, not every row's.
/// Anything it can't patch (a reset, a gap in the log, a change to an input
/// every row reads — `globals`) rebuilds them all, as before.
@MainActor
final class FeedTableRows {
    private(set) var items: [FeedTableItem] = []
    private var index: [Int64: Int] = [:]
    private var revision: Int?
    private var globals: FeedTableKey?

    #if DEBUG
    static var _testKeysBuilt = 0
    #endif

    /// - ids: the feed's row ids (Message.viewID), in order.
    /// - changes: `model.feedChanges(since:)` for the revision last applied.
    /// - item: builds the item for row `i` of the feed.
    func update<G: Equatable>(count: Int, revision now: Int, changes: (Int) -> [FeedChange]?,
                              globals newGlobals: G, item: (Int) -> FeedTableItem) -> [FeedTableItem] {
        let g = FeedTableKey(newGlobals)
        guard let last = revision, let globals, globals == g,
              let log = changes(last), patch(log, count: count, item: item) else {
            rebuild(count: count, item: item)
            self.revision = now
            self.globals = g
            return items
        }
        self.revision = now
        return items
    }

    private func rebuild(count: Int, item: (Int) -> FeedTableItem) {
        items = (0..<count).map { make($0, item) }
        index = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // false = can't patch; rebuild instead.
    private func patch(_ log: [FeedChange], count: Int, item: (Int) -> FeedTableItem) -> Bool {
        var appended = 0
        var touched = Set<Int64>()
        for change in log {
            switch change {
            case .reset: return false
            case .appended(let n): appended += n
            case .updated(let ids): touched.formUnion(ids)
            }
        }
        guard items.count + appended == count else { return false }
        for id in touched {
            guard let i = index[id] else { continue } // not a feed row (a thread reply)
            items[i] = make(i, item)
        }
        for i in items.count..<count {
            let new = make(i, item)
            index[new.id] = i
            items.append(new)
        }
        return true
    }

    private func make(_ i: Int, _ item: (Int) -> FeedTableItem) -> FeedTableItem {
        #if DEBUG
        Self._testKeysBuilt += 1
        #endif
        return item(i)
    }
}

/// A reading position: this row (FeedTableItem.id), its top this fraction of
/// the viewport's height below the viewport's top.
struct FeedTableAnchor: Equatable {
    let id: Int64
    let fraction: CGFloat
}

/// The handle a container keeps to drive the table: follow state and scrolls.
@MainActor
final class FeedTableController: ObservableObject {
    fileprivate weak var coordinator: FeedTableCoordinator?

    /// True while the reader is at the newest row (or hasn't left it).
    /// Published only when it flips, so a container can show "jump to latest".
    @Published fileprivate(set) var isFollowing = true

    /// Called when the reader scrolls near the oldest loaded row. Returns
    /// whether it took the request; a refusal (not ready yet, a page already
    /// loading) leaves it armed for the next `nearTopAgain`.
    var onNearTop: (() -> Bool)?

    /// The row under the pointer (FeedTableItem.id), or nil once it leaves —
    /// from ONE tracking area on the table, re-read when the content scrolls
    /// under a still pointer. Called only when it changes.
    var onHoverRow: ((Int64?, NSWindow?) -> Void)?

    /// False until the transcript has stopped moving after it mounted: rows
    /// loaded at the real width, the composer done settling the viewport, the
    /// newest row landed. A container keeps the table hidden until then, so a
    /// chat switch never shows rows re-wrapping or the offset correcting —
    /// which is also what kept the overlay scrollbar appearing (it shows
    /// whenever the clip view scrolls under a visible reader).
    @Published fileprivate(set) var isSettled = false

    /// Where to open instead of the newest row (a chat the reader left
    /// scrolled back). Read once, when that row first loads.
    var initialAnchor: FeedTableAnchor?
    /// Where the reader is — nil while following the newest row. Kept current
    /// as they scroll, so a container can save it on the way out.
    fileprivate(set) var readingAnchor: FeedTableAnchor?

    /// True once the reader is far enough up that "jump to latest" earns its
    /// place (400pt from the end). Published only when it flips.
    @Published fileprivate(set) var isFarFromEnd = false

    func scrollToEnd(animated: Bool = false) { coordinator?.scrollToEnd(animated: animated) }

    /// Lands the row with this id at the top of the visible band, `topFraction`
    /// of the band below it. Clamped at the end of the chat, that's following.
    func scrollTo(id: Int64, topFraction: CGFloat = 0, animated: Bool = false) {
        coordinator?.scrollTo(id: id, topFraction: topFraction, animated: animated)
    }

    /// Whether the whole row is in the visible band (under the header, above
    /// the composer).
    func isRowVisible(id: Int64) -> Bool { coordinator?.isRowVisible(id: id) ?? false }

    /// Scrolls as little as it takes to show the row's bottom edge.
    func scrollIntoView(id: Int64) { coordinator?.scrollIntoView(id: id) }

    /// Something changed that a refused or fruitless near-top ask was waiting
    /// on (the pane became active, a page landed): ask again if still there.
    func nearTopAgain() { coordinator?.nearTopAgain() }

    #if DEBUG
    var _testScrollView: NSScrollView? { coordinator?.scrollView }
    #endif
}

struct FeedTableView<Row: View>: NSViewRepresentable {
    var items: [FeedTableItem]
    var controller: FeedTableController
    /// The width rows are laid out to, when it isn't simply the table's: a
    /// container that quantises its stage (16pt steps) says so, and the table
    /// then re-measures on those steps, not on every point of a resize.
    var layoutWidth: CGFloat? = nil
    /// Which chat this is: measured heights are remembered per chat, because
    /// row ids repeat across spaces.
    var heightScope = ""
    /// What overlaps the table's top and bottom (a frosted header, the
    /// composer): the rows scroll beneath, and rest clear of them.
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// False for a mounted pane that isn't the one on screen (RootView keeps
    /// visited spaces alive at opacity 0): hidden from VoiceOver and pointer
    /// alike, which opacity alone doesn't do for an AppKit view.
    var isActive = true
    /// Builds the row at `index` of `items`. Called to draw a cell and to
    /// measure a row whose height isn't cached — never for rows off screen.
    var row: (Int) -> Row

    func makeCoordinator() -> FeedTableCoordinator { FeedTableCoordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let c = context.coordinator
        controller.coordinator = c
        c.controller = controller
        c.build = { AnyView(row($0)) }
        c.layoutWidth = layoutWidth
        c.heightScope = heightScope
        let sv = c.makeScrollView(items: items)
        sv.isHidden = !isActive
        c.setInsets(top: topInset, bottom: bottomInset)
        return sv
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        controller.coordinator = c
        c.controller = controller
        c.layoutWidth = layoutWidth
        c.heightScope = heightScope
        if nsView.isHidden == isActive { nsView.isHidden = !isActive }
        // Rows first, then insets: changing the insets can tile, and a tile
        // builds rows. The rows closure and the items are one snapshot of the
        // feed and only ever change together (see apply).
        c.apply(items, build: { AnyView(row($0)) })
        c.setInsets(top: topInset, bottom: bottomInset)
    }
}

@MainActor
final class FeedTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    fileprivate var build: (Int) -> AnyView = { _ in AnyView(EmptyView()) }
    fileprivate weak var controller: FeedTableController?
    fileprivate private(set) var scrollView: NSScrollView!
    private var table: NSTableView!
    private var items: [FeedTableItem] = []

    fileprivate private(set) var isFollowing = true {
        didSet { if controller?.isFollowing != isFollowing { controller?.isFollowing = isFollowing } }
    }
    // One near-top call per approach: re-armed when rows arrive at the top.
    private var nearTopFired = false
    // The clip origin the last bounds change left — a size-only change (the
    // composer growing) isn't the reader scrolling.
    private var lastOriginY: CGFloat?
    // Settling (FeedTableController.isSettled): quiet for `settleQuiet` after
    // the last movement, or `settleCap` after loading, whichever comes first.
    private static let settleQuiet: TimeInterval = 0.06
    private static let settleCap: TimeInterval = 0.4
    private var loadedAt: TimeInterval?
    private var settleWork: DispatchWorkItem?
    // Breathing room above the first row and below the newest.
    private static let edge: CGFloat = 6
    // An initial anchor still waiting for its row (a chat whose history loads
    // after the mount). Dropped once landed, or once the reader scrolls.
    private var initialPending = true
    // Our own scrolls and applies post bounds changes too; only the reader's
    // may decide whether we're following.
    private var programmatic = 0

    // Heights per row and width, valid while the row draws the same thing
    // (its key): an unchanged row is measured once, however often the data
    // republishes. Shared by every table, because NSTableView asks for EVERY
    // row's height when it loads (it needs the total) — so switching back to
    // a chat must find its rows already measured, or each switch re-measures
    // the whole loaded history. A stale entry (same id, different key: an
    // edit) is simply re-measured.
    // Bounded crudely: the cap is far above a session's working set, and
    // dropping it costs one re-measure per visible chat, never a wrong height.
    private struct HeightSlot: Hashable { let scope: String; let id: Int64 }
    private static var heights: [HeightSlot: (key: FeedTableKey, width: CGFloat, height: CGFloat)] = [:]
    private static let heightsCap = 50_000
    private var width: CGFloat = 0
    fileprivate var layoutWidth: CGFloat?
    fileprivate var heightScope = ""
    // What a measured height is valid for: the container's layout width, or
    // failing that the table's own.
    private var heightWidth: CGFloat { layoutWidth ?? width }
    // Measuring builds the row, so the host that measured it is kept to BE
    // its cell: a new message's bubble is built once, not once to measure and
    // again to draw (most of an arrival's cost, profiled 2026-11-05). A row
    // scrolled away parks its host here too, so coming back finds it as it
    // was — loaded, and with whatever state it held. Bounded, oldest out:
    // AppKit measures a chat from the top, so after an open what's left is the
    // newest, the ones about to be drawn.
    private var prebuilt: [Int64: (key: FeedTableKey, width: CGFloat, host: NSHostingController<AnyView>)] = [:]
    private var prebuiltOrder: [Int64] = []
    private static let prebuiltCap = 40
    // Row lookup for the live height reports, rebuilt when the rows change.
    private var rowIndex: [Int64: Int]?
    // Rows whose live height just changed, flushed together next turn.
    private var pendingHeightRows = Set<Int64>()

    #if DEBUG
    static var _testRowsBuilt = 0
    static var _testRowsMeasured = 0
    static var _testHostsBuilt = 0
    static var _testHeightCorrections = 0
    // Called with the item id a row was just built for (the builder has run).
    static var _testBuilt: ((Int64) -> Void)?
    static func _testForgetHeights() { heights.removeAll() }
    #endif

    fileprivate func makeScrollView(items: [FeedTableItem]) -> NSScrollView {
        let table = FeedNSTable()
        table.setAccessibilityLabel("Messages")
        table.allowsTypeSelect = false
        table.headerView = nil
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.style = .plain
        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self

        let sv = FeedScrollView()
        sv.coordinatorRef = self
        sv.documentView = table
        // Overlay scrollers appear when the clip view scrolls, even a scroll
        // we make while the table is hidden — and they linger past the reveal
        // ("the scrollbar becomes visible for a second" on every switch). So
        // an overlay scroller only arrives once the table has settled. Legacy
        // (always-shown) scrollers take width, so they're there from the
        // start — adding one later would re-wrap every row.
        sv.hasVerticalScroller = NSScroller.preferredScrollerStyle == .legacy
        sv.drawsBackground = false
        // Vertical only: a sideways trackpad scroll has nothing to rubber-band.
        sv.horizontalScrollElasticity = .none
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = NSEdgeInsets(top: Self.edge, left: 0, bottom: Self.edge, right: 0)
        sv.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                               name: NSView.boundsDidChangeNotification,
                                               object: sv.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollStarted),
                                               name: NSScrollView.willStartLiveScrollNotification, object: sv)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollEnded),
                                               name: NSScrollView.didEndLiveScrollNotification, object: sv)
        sv.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(frameChanged),
                                               name: NSView.frameDidChangeNotification,
                                               object: sv.contentView)
        self.table = table
        self.scrollView = sv
        self.items = items
        table.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil))
        // No rows until the viewport has its real width (frameChanged): a
        // height measured at the placeholder width is thrown away a moment
        // later, so loading early measured the whole history twice.
        return sv
    }

    // ---- applying data ------------------------------------------------------

    // The shapes a publish takes, cheapest first. Rows are compared by id, so
    // the common cases (a message joining the end, an edit, a page of history
    // arriving at the top) touch only the rows they change.
    //
    // `new` and `newBuild` are one snapshot of the feed: `build` indexes the
    // same list `items` describes, so they change together, always. A rows
    // closure ahead of its items built each row from the wrong message.
    fileprivate func apply(_ new: [FeedTableItem], build newBuild: @escaping (Int) -> AnyView) {
        // A page of history arriving mid-fling waits for the fling to end:
        // writing the offset under a live scroll kills its momentum (the iOS
        // feed's lesson). Everything else applies, as the reader expects.
        if liveScrolling, width > 0, new.count > items.count, new.last?.id == items.last?.id,
           new.first?.id != items.first?.id {
            held = (new, newBuild)
            return
        }
        held = nil
        build = newBuild
        guard new != items else { return }
        guard width > 0 else { items = new; return } // loads at first width
        mayHaveMoved("rows")
        rowIndex = nil
        defer {
            // The row under a still pointer may have changed under it (a
            // message's echo gives it its server id).
            if let hoveredRow { controller?.onHoverRow?(hoveredRow, table.window) }
            // A chat whose history arrived after the mount: its saved
            // position's row may only be here now.
            landInitially()
            noteMovement() // still hidden? rows arriving restart the wait
        }
        let old = items
        let oldIDs = old.map(\.id), newIDs = new.map(\.id)
        programmatic += 1
        defer { programmatic -= 1 }

        if oldIDs == newIDs {
            items = new
            let changed = IndexSet(new.indices.filter { new[$0].key != old[$0].key })
            redraw(changed)
            return
        }
        // One contiguous run inserted or removed between a common head and a
        // common tail — a message joining the end (or just above the typing
        // row), a page of history at the top, a delete. Anything else (a
        // re-sort, a trim and an arrival at once) reloads.
        var head = 0
        while head < oldIDs.count, head < newIDs.count, oldIDs[head] == newIDs[head] { head += 1 }
        var tail = 0
        while tail < oldIDs.count - head, tail < newIDs.count - head,
              oldIDs[oldIDs.count - 1 - tail] == newIDs[newIDs.count - 1 - tail] { tail += 1 }
        let removed = head..<(oldIDs.count - tail)
        let inserted = head..<(newIDs.count - tail)
        // Rows kept on both sides whose content changed in the same publish.
        let keptChanged = IndexSet((0..<head).filter { new[$0].key != old[$0].key }
            + (0..<tail).compactMap { k -> Int? in
                let o = old.count - 1 - k, n = new.count - 1 - k
                return new[n].key != old[o].key ? n : nil
            })
        if removed.isEmpty != inserted.isEmpty {
            // A page arriving at the top keeps the reader's row where it was
            // even while following (there's nothing new at the bottom).
            let atTop = head == 0 && !inserted.isEmpty
            if atTop { nearTopFired = false }
            let anchor = isFollowing && !atTop ? nil : captureAnchor()
            items = new
            if inserted.isEmpty {
                // One message deleted fades; a trim doesn't.
                let fade = removed.count == 1 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                table.removeRows(at: IndexSet(removed), withAnimation: fade ? .effectFade : [])
            } else {
                table.insertRows(at: IndexSet(inserted), withAnimation: [])
            }
            redraw(keptChanged)
            restore(anchor)
            return
        }
        // Anything else (a re-sort; a trim and an arrival in one publish):
        // reload, keeping the reader's row if they're reading, the tail if
        // they're following.
        let anchor = isFollowing ? nil : captureAnchor()
        items = new
        table.reloadData()
        restore(anchor)
    }

    // Rows whose key changed. One on screen keeps its host and its @State
    // (an image already decoded, a card already fetched, an open picker): it
    // gets the new content, and reports its own height if that changed. One
    // off screen just needs measuring again when it's next asked for.
    private func redraw(_ rows: IndexSet) {
        guard !rows.isEmpty else { return }
        let anchor = isFollowing ? nil : captureAnchor()
        var offscreen = IndexSet()
        for row in rows {
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HostCell,
               let host = cell.host {
                carryHeight(row)
                host.rootView = rowRoot(row)
                cell.drawnKey = items[row].key
            } else if !carryHeight(row) {
                offscreen.insert(row)
            }
        }
        if !offscreen.isEmpty { noteHeights(offscreen) }
        restore(anchor)
    }

    // A row whose content changed keeps the height it had until it next draws
    // and reports the real one. So Text Size, a theme change or a resize step
    // touches only the rows on screen — not a re-measure of the whole history
    // for rows nobody is looking at (false = no height to carry; measure it).
    @discardableResult
    private func carryHeight(_ row: Int) -> Bool {
        let slot = HeightSlot(scope: heightScope, id: items[row].id)
        guard let hit = Self.heights[slot] else { return false }
        Self.heights[slot] = (items[row].key, heightWidth, hit.height)
        return true
    }

    // Outside an animation group AppKit animates a height change.
    private func noteHeights(_ rows: IndexSet) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: rows)
        }
    }

    private var liveScrolling = false
    private var held: (items: [FeedTableItem], build: (Int) -> AnyView)?
    @objc private func liveScrollStarted() { liveScrolling = true }
    @objc private func liveScrollEnded() {
        liveScrolling = false
        if let held { apply(held.items, build: held.build) }
    }

    // ---- keeping the reader's place ----------------------------------------

    private struct Anchor { let id: Int64; let delta: CGFloat }

    // The row at the top of the viewport and how far into it the viewport
    // starts. Restoring it after a change keeps what the reader sees still.
    private func captureAnchor() -> Anchor? {
        let top = scrollView.contentView.bounds.minY
        let row = table.row(at: NSPoint(x: 1, y: max(0, top) + 1))
        guard row >= 0, row < items.count else { return nil }
        return Anchor(id: items[row].id, delta: top - table.rect(ofRow: row).minY)
    }

    // nil = follow the tail if following, otherwise leave the offset alone.
    private func restore(_ anchor: Anchor?) {
        guard let anchor else {
            if isFollowing { scrollToEnd() }
            return
        }
        guard let row = items.firstIndex(where: { $0.id == anchor.id }) else { return }
        setOffset(table.rect(ofRow: row).minY + anchor.delta)
    }

    // ---- scrolling ----------------------------------------------------------

    fileprivate func scrollToEnd(animated: Bool = false) {
        // From scrollback, this is a jump someone asked for (their own send,
        // the ↓ button), not a correction.
        let jump = !isFollowing
        defer { if jump { readerMoved() } }
        isFollowing = true
        controller?.readingAnchor = nil
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Glide, then land for real: rows coming into view report their
            // true heights only once they're there.
            animate(to: maxOffset, duration: 0.2) { [weak self] in
                if self?.isFollowing == true { self?.scrollToEnd() }
            }
            return
        }
        // AppKit keeps an ESTIMATED height for an inserted row it isn't
        // showing, and asks for the real one only once the row comes into
        // view — so for a reader scrolled back, the end is short until we're
        // there (an own send measured 88pt where the table assumed 45). Land,
        // let the now-visible rows report their heights, and land again, all
        // before anything draws. Converges in one extra round.
        for _ in 0..<3 {
            let target = maxOffset
            setOffset(target)
            // Re-tile, not a layout pass: tiling makes the table ask for the
            // real heights of the rows now in view. A full layout of the
            // scroll view (cells and all) here was most of an arrival's
            // main-thread time (profiled 2026-11-05).
            table.tile()
            if abs(maxOffset - target) < 0.5 { break }
        }
    }

    // The offset range, with the content insets: -top shows the first row's
    // breathing room, the end shows the newest row's.
    private var minOffset: CGFloat { -scrollView.contentInsets.top }
    private var maxOffset: CGFloat {
        max(minOffset, table.frame.height - scrollView.contentView.bounds.height + scrollView.contentInsets.bottom)
    }

    fileprivate func scrollTo(id: Int64, topFraction: CGFloat, animated: Bool) {
        guard let row = items.firstIndex(where: { $0.id == id }) else { return }
        let band = visibleBand
        go(to: table.rect(ofRow: row).minY - scrollView.contentInsets.top - topFraction * band.height,
           animated: animated)
    }

    fileprivate func scrollIntoView(id: Int64) {
        guard let row = items.firstIndex(where: { $0.id == id }) else { return }
        go(to: table.rect(ofRow: row).maxY - scrollView.contentView.bounds.height + scrollView.contentInsets.bottom,
           animated: false)
    }

    fileprivate func isRowVisible(id: Int64) -> Bool {
        guard let row = items.firstIndex(where: { $0.id == id }) else { return false }
        let r = table.rect(ofRow: row), band = visibleBand
        return r.minY >= band.minY - 0.5 && r.maxY <= band.maxY + 0.5
    }

    // The part of the clip view no header or composer overlaps.
    private var visibleBand: CGRect {
        let clip = scrollView.contentView.bounds, i = scrollView.contentInsets
        return CGRect(x: clip.minX, y: clip.minY + i.top, width: clip.width,
                      height: max(1, clip.height - i.top - i.bottom))
    }

    // A deliberate scroll: following is whether it landed at the end (a jump
    // clamped there is the newest message, not scrollback).
    private func go(to y: CGFloat, animated: Bool) {
        let target = min(max(minOffset, y), maxOffset)
        isFollowing = maxOffset - target < 8
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animate(to: target, duration: 0.25) { [weak self] in self?.updateReading() }
        } else {
            setOffset(target)
            updateReading()
            readerMoved()
        }
    }

    // Ours for its whole length: the frames of an animated scroll aren't the
    // reader moving, and the first of them would otherwise read as leaving
    // the newest row.
    private func animate(to target: CGFloat, duration: TimeInterval, then: @escaping @MainActor () -> Void) {
        programmatic += 1
        deliberate += 1
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.programmatic -= 1
                self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                self.lastOriginY = self.scrollView.contentView.bounds.origin.y
                then()
                self.deliberate -= 1
                self.readerMoved()
            }
        })
    }

    // ---- what overlaps the table ------------------------------------------

    fileprivate func setInsets(top: CGFloat, bottom: CGFloat) {
        let new = NSEdgeInsets(top: top + Self.edge, left: 0, bottom: bottom + Self.edge, right: 0)
        let old = scrollView.contentInsets
        guard old.top != new.top || old.bottom != new.bottom else { return }
        // AppKit nudges the clip's origin when the insets change: that isn't
        // the reader scrolling, and mustn't read as leaving the newest row.
        programmatic += 1
        defer { programmatic -= 1 }
        scrollView.contentInsets = new
        // And the clip view's own copy, which otherwise lags to its next tile:
        // a layout in between clamped a landing back by the difference, and
        // that clamp read as the reader leaving the newest row.
        scrollView.contentView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.contentInsets = new
        // The scroller stays in the band the reader can see.
        scrollView.scrollerInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        guard width > 0 else { return }
        noteMovement()
        mayHaveMoved("insets(top \(Int(new.top - old.top)) bottom \(Int(new.bottom - old.bottom)))")
        // The composer grew over the newest message: a following reader's
        // newest row stays clear of it.
        if isFollowing { scrollToEnd() }
    }

    // ---- reaching the top ---------------------------------------------------

    private func checkNearTop() {
        guard !nearTopFired, !items.isEmpty, width > 0,
              scrollView.contentView.bounds.minY < 400 else { return }
        nearTopFired = true
        DispatchQueue.main.async { [weak self] in
            // Refused: stay armed, or a chat too short to scroll away from the
            // top could never ask again.
            if self?.controller?.onNearTop?() == false { self?.nearTopFired = false }
        }
    }

    fileprivate func nearTopAgain() {
        nearTopFired = false
        checkNearTop()
    }

    private func setOffset(_ y: CGFloat) {
        programmatic += 1
        defer { programmatic -= 1 }
        let target = min(max(minOffset, y), maxOffset)
        if abs(scrollView.contentView.bounds.origin.y - target) > 0.25 {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: target))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            noteMovement()
        }
        lastOriginY = scrollView.contentView.bounds.origin.y
    }

    // Something moved before the table was revealed: wait for quiet again.
    private func noteMovement() {
        guard let controller, !controller.isSettled, width > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if loadedAt == nil { loadedAt = now }
        settleWork?.cancel()
        let late = now - (loadedAt ?? now) >= Self.settleCap
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scrollView.hasVerticalScroller = true
            self.controller?.isSettled = true
            self.revealedAt = ProcessInfo.processInfo.systemUptime
            self.shown = self.whatIsShown()
            // Opened already near the top (a short window of rows): the edge
            // that loads older history will never be crossed, so check once.
            self.checkNearTop()
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (late ? 0 : Self.settleQuiet), execute: work)
    }

    // ---- the hop recorder ---------------------------------------------------

    // 🤖 Once a chat is revealed, nothing the APP does may be seen to move it:
    // a following reader's newest row rests where it rests, a reader in
    // scrollback keeps their top row where it is. This watches that promise
    // in the running app, where the fixtures can't reach (real photos, real
    // cards, a real network answering late), and names what broke it:
    // `feed.hop` in the perf ledger, with the causes that ran since the last
    // frame and how far the reader's content moved. The feed tests assert the
    // same list is empty (_testHops). Nothing here moves anything.
    private struct Shown: Equatable { var following: Bool; var anchor: Int64?; var y: CGFloat }
    private var shown: Shown?
    private var hopCauses: [String] = []
    private var hopCheckQueued = false
    private var revealedAt: TimeInterval?
    // A scroll the reader asked for (their own, a jump, the ↓ button) and a
    // re-wrap at a new width move content on purpose.
    private var deliberate = 0
    private static let hopLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.elevenmessenger.messenger",
                                       category: "feed.hop")
    #if DEBUG
    static var _testHops: [String] = []
    #endif

    // Where the reader's content sits IN THE WINDOW: following, the bottom of
    // the newest row; reading, the top of the first visible row. The window,
    // not the scroll view: a pinned transcript whose composer band changes
    // height keeps its offset "right" while every row on screen moves.
    private func whatIsShown() -> Shown? {
        guard width > 0, !items.isEmpty, table.window != nil else { return nil }
        if isFollowing {
            let r = table.rect(ofRow: items.count - 1)
            return Shown(following: true, anchor: nil, y: table.convert(NSPoint(x: 0, y: r.maxY), to: nil).y)
        }
        guard let a = captureAnchor(), let row = rowIndexOf(a.id) else { return nil }
        let r = table.rect(ofRow: row)
        return Shown(following: false, anchor: a.id, y: table.convert(NSPoint(x: 0, y: r.minY), to: nil).y)
    }

    // Something of ours may have moved the transcript: compare once this
    // turn's work is done, so a move and its correction in one pass (an
    // insert and the scroll to it) count as what they are — nothing.
    private func mayHaveMoved(_ cause: String) {
        guard controller?.isSettled == true else { return }
        if hopCauses.last != cause, hopCauses.count < 6 { hopCauses.append(cause) }
        guard !hopCheckQueued else { return }
        hopCheckQueued = true
        DispatchQueue.main.async { [weak self] in self?.checkForHop() }
    }

    private func checkForHop() {
        hopCheckQueued = false
        let causes = hopCauses
        hopCauses = []
        let now = whatIsShown()
        defer { shown = now }
        guard deliberate == 0, !liveScrolling, let was = shown, let now,
              was.following == now.following, was.anchor == now.anchor,
              abs(was.y - now.y) > 0.5 else { return }
        let since = revealedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        let detail = "\(causes.joined(separator: "+")) \(now.following ? "following" : "reading") "
            + "dy=\(Int((now.y - was.y).rounded())) t=\(String(format: "%.2f", since))s"
        // The ledger keeps the ones around a reveal: later, the composer
        // growing under the reader's own typing moves the rows on purpose.
        if since < 3 {
            Perf.event("feed.hop", detail: detail)
            // …and the unified log, readable without the app's cooperation:
            //   log show --last 10m --predicate 'category == "feed.hop"'
            // Causes and distances only, never content.
            Self.hopLog.notice("\(detail, privacy: .public)")
        }
        #if DEBUG
        Self._testHops.append(detail)
        #endif
    }

    // The reader (or a jump they asked for) moved it: that's the new normal.
    private func readerMoved() {
        guard controller?.isSettled == true else { return }
        shown = whatIsShown()
    }

    // ---- hover ------------------------------------------------------------

    private var hoveredRow: Int64?
    #if DEBUG
    // The harness's stand-in for the real pointer (window coordinates).
    var _testPointer: NSPoint?
    #endif

    @objc func mouseEntered(with event: NSEvent) { hover(at: event.locationInWindow) }
    @objc func mouseMoved(with event: NSEvent) { hover(at: event.locationInWindow) }
    @objc func mouseExited(with event: NSEvent) { hover(at: nil) }

    // A scroll under a still pointer moves no mouse: re-read what's under it.
    private func rehover() {
        #if DEBUG
        if let p = _testPointer { return hover(at: p) }
        #endif
        guard hoveredRow != nil, let window = table.window, window.isKeyWindow,
              NSEvent.pressedMouseButtons == 0 else { return }
        hover(at: window.mouseLocationOutsideOfEventStream)
    }

    #if DEBUG
    func _testHover(at windowPoint: NSPoint?) {
        _testPointer = windowPoint
        hover(at: windowPoint)
    }
    #endif

    private func hover(at windowPoint: NSPoint?) {
        var id: Int64?
        if let windowPoint {
            let p = table.convert(windowPoint, from: nil)
            if table.visibleRect.contains(p) {
                let row = table.row(at: p)
                if row >= 0, row < items.count { id = items[row].id }
            }
        }
        guard id != hoveredRow else { return }
        hoveredRow = id
        controller?.onHoverRow?(id, table.window)
    }

    @objc private func boundsChanged() {
        rehover()
        let clip = scrollView.contentView.bounds
        // Leaving the top re-arms it (a failed load, a page that added nothing).
        if clip.minY >= 400 { nearTopFired = false }
        checkNearTop()
        let far = maxOffset - clip.minY > 400
        if controller?.isFarFromEnd != far { controller?.isFarFromEnd = far }
        // Only the reader moving the ORIGIN decides following: a size-only
        // change (the viewport shrinking under a growing composer) would read
        // as "scrolled away" at the old origin, and the follow-up re-pin
        // would be skipped — the newest row left behind the composer.
        let originMoved = lastOriginY.map { abs($0 - clip.origin.y) > 0.25 } ?? true
        lastOriginY = clip.origin.y
        guard programmatic == 0, originMoved else {
            if originMoved { mayHaveMoved("scroll") }
            return
        }
        isFollowing = maxOffset - clip.minY < 8
        initialPending = false // the reader has taken over
        updateReading()
        readerMoved()
    }

    // Open on the saved reading position if its row is here: that row's top
    // where it was, before anything draws. false = no anchor (or not yet).
    @discardableResult
    private func landInitially() -> Bool {
        guard initialPending, let a = controller?.initialAnchor,
              let row = items.firstIndex(where: { $0.id == a.id }) else { return false }
        initialPending = false
        isFollowing = false
        setOffset(table.rect(ofRow: row).minY - a.fraction * scrollView.contentView.bounds.height)
        // Clamped to the end (the anchor was near the bottom): that IS following.
        if maxOffset - scrollView.contentView.bounds.minY < 8 { isFollowing = true }
        updateReading()
        return true
    }

    private func updateReading() {
        guard let controller else { return }
        guard !isFollowing, let a = captureAnchor() else {
            if isFollowing { controller.readingAnchor = nil }
            return
        }
        let clipH = max(1, scrollView.contentView.bounds.height)
        controller.readingAnchor = FeedTableAnchor(id: a.id, fraction: -a.delta / clipH)
    }

    // A new width re-wraps every row: drop the measured heights (they're keyed
    // on width anyway) and tell the table, holding the reader's place.
    @objc private func frameChanged() {
        let w = scrollView.contentView.bounds.width
        if width == 0 {
            guard w > 1 else { return }
            width = w
            table.reloadData()
            if !landInitially() { scrollToEnd() }
            noteMovement()
            return
        }
        noteMovement()
        guard abs(w - width) > 0.5 else {
            mayHaveMoved("frame")
            if isFollowing { scrollToEnd() } // a shorter viewport
            return
        }
        width = w
        // A new width re-wraps the rows: where they sit afterwards is new.
        deliberate += 1
        DispatchQueue.main.async { [weak self] in
            self?.deliberate -= 1
            self?.readerMoved()
        }
        // A container that lays rows out to its own width re-keys them when
        // that steps; there's nothing to re-measure at every point of a resize.
        guard layoutWidth == nil else {
            if isFollowing { scrollToEnd() }
            return
        }
        let anchor = isFollowing ? nil : captureAnchor()
        programmatic += 1
        noteHeights(IndexSet(items.indices))
        programmatic -= 1
        restore(anchor)
    }

    // ---- what a row really measures ---------------------------------------

    // A row's live content reports its height whenever it changes — a link
    // card arriving, an image, anything that grows after it was measured. The
    // measurement was only ever a first guess (off-screen, `.task` never runs),
    // so nothing has to know the list of things that can grow, and a row can't
    // stay clipped because one was missed.
    private func rowReported(_ id: Int64, _ reported: CGFloat) {
        guard width > 0 else { return }
        guard let row = rowIndexOf(id), row < items.count else { return }
        let h = max(1, ceil(reported))
        let slot = HeightSlot(scope: heightScope, id: id)
        if let hit = Self.heights[slot], hit.key == items[row].key, hit.width == heightWidth,
           abs(hit.height - h) < 0.5 { return }
        Self.heights[slot] = (items[row].key, heightWidth, h)
        #if DEBUG
        Self._testHeightCorrections += 1
        #endif
        let idle = pendingHeightRows.isEmpty
        pendingHeightRows.insert(id)
        guard idle else { return }
        // Not from inside the SwiftUI update that reported it.
        DispatchQueue.main.async { [weak self] in self?.flushHeights() }
    }

    private func flushHeights() {
        let ids = pendingHeightRows
        pendingHeightRows = []
        let rows = IndexSet(items.indices.filter { ids.contains(items[$0].id) })
        guard !rows.isEmpty else { return }
        mayHaveMoved("heights")
        programmatic += 1
        defer { programmatic -= 1 }
        let anchor = isFollowing ? nil : captureAnchor()
        noteHeights(rows)
        restore(anchor)
        noteMovement() // still hidden? a correction restarts the wait
    }

    // What goes in a host: the row at its ideal height (never compressed to
    // the frame, so text can't truncate), top-aligned, reporting that height.
    private func rowRoot(_ row: Int) -> AnyView {
        let id = items[row].id
        #if DEBUG
        defer { Self._testBuilt?(id) }
        #endif
        return AnyView(build(row)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] h in
                self?.rowReported(id, h)
            }
            .frame(maxWidth: .infinity, alignment: .top))
    }

    // A FRESH host per row, never one reconfigured across rows: a shared
    // sizing host swaps its tree asynchronously and can answer with the
    // PREVIOUS row's height, and a reused one carries a message's @State into
    // the next (the iOS feed learned both). No safe areas: the row is placed
    // by the table, and a cell under the title bar or the composer must not
    // have its content evicted from inside.
    private func makeHost(_ row: Int) -> NSHostingController<AnyView> {
        #if DEBUG
        Self._testHostsBuilt += 1
        #endif
        let host = NSHostingController(rootView: rowRoot(row))
        host.sizingOptions = []
        host.safeAreaRegions = []
        return host
    }

    // ---- NSTableView --------------------------------------------------------

    func numberOfRows(in tableView: NSTableView) -> Int { width > 0 ? items.count : 0 }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let w = width
        let id = items[row].id
        let slot = HeightSlot(scope: heightScope, id: id)
        if let hit = Self.heights[slot], hit.key == items[row].key, hit.width == heightWidth { return hit.height }
        #if DEBUG
        Self._testRowsMeasured += 1
        #endif
        // An unbounded height asks for the IDEAL size at this width — a bounded
        // proposal lets SwiftUI Text satisfy it by truncating.
        let host = makeHost(row)
        let h = max(1, ceil(host.sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude)).height))
        if Self.heights.count >= Self.heightsCap { Self.heights.removeAll(keepingCapacity: true) }
        Self.heights[slot] = (items[row].key, heightWidth, h)
        park(host, id: id, key: items[row].key)
        return h
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        #if DEBUG
        Self._testRowsBuilt += 1
        #endif
        let id = NSUserInterfaceItemIdentifier("feed-row")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? HostCell ?? HostCell(identifier: id)
        let rowID = items[row].id
        if let kept = prebuilt.removeValue(forKey: rowID) {
            prebuiltOrder.removeAll { $0 == rowID }
            cell.adopt(kept.key == items[row].key && kept.width == width ? kept.host : makeHost(row),
                       id: rowID, key: items[row].key)
        } else {
            cell.adopt(makeHost(row), id: rowID, key: items[row].key)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    // A row leaving the screen parks its host (see `prebuilt`).
    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        guard let cell = rowView.view(atColumn: 0) as? HostCell, let parked = cell.release() else { return }
        park(parked.host, id: parked.id, key: parked.key)
    }

    private func park(_ host: NSHostingController<AnyView>, id: Int64, key: FeedTableKey) {
        if prebuilt[id] == nil { prebuiltOrder.append(id) }
        prebuilt[id] = (key, width, host)
        if prebuiltOrder.count > Self.prebuiltCap { prebuilt[prebuiltOrder.removeFirst()] = nil }
    }

    private func rowIndexOf(_ id: Int64) -> Int? {
        if rowIndex == nil {
            rowIndex = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
        return rowIndex?[id]
    }

    private final class HostCell: NSTableCellView {
        private(set) var host: NSHostingController<AnyView>?
        private var rowID: Int64?
        // What the host is drawing, which a publish can have moved past by the
        // time the row leaves: a parked host is only ever reused for this key.
        var drawnKey: FeedTableKey?
        init(identifier: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            self.identifier = identifier
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        // The cell goes back to AppKit's pool empty: a host still in it could
        // be claimed by another row and then pulled out from under that row
        // when this cell is reused.
        func release() -> (host: NSHostingController<AnyView>, id: Int64, key: FeedTableKey)? {
            defer { host = nil; rowID = nil; drawnKey = nil }
            guard let host, let rowID, let drawnKey else { return nil }
            host.view.removeFromSuperview()
            return (host, rowID, drawnKey)
        }

        func adopt(_ new: NSHostingController<AnyView>, id: Int64, key: FeedTableKey) {
            if let host, host.view.superview === self { host.view.removeFromSuperview() }
            host = new
            rowID = id
            drawnKey = key
            new.view.frame = bounds
            new.view.autoresizingMask = [.width, .height]
            addSubview(new.view)
        }
    }
}

// 🤖 A table that isn't a control: it never takes first responder, so a click
// on a gap between messages can't pull the caret out of the composer, while
// selectable text inside its cells still can (an NSTableView otherwise vets
// who in its rows may become first responder).
final class FeedNSTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

// 🤖 The transcript's scroll view. Counts AppKit's scroller flashes (DEBUG) so
// a test can hold the switch to "no scrollbar appears".
final class FeedScrollView: NSScrollView {
    fileprivate weak var coordinatorRef: FeedTableCoordinator?
    #if DEBUG
    static var _testFlashes = 0
    /// Whether the container would show the table yet (isSettled).
    var _testIsSettled: Bool { coordinatorRef?.controller?.isSettled ?? false }
    /// Stand in for the pointer at a window point (nil = gone).
    func _testHover(at windowPoint: NSPoint?) { coordinatorRef?._testHover(at: windowPoint) }
    #endif
    override func flashScrollers() {
        #if DEBUG
        Self._testFlashes += 1
        #endif
        super.flashScrollers()
    }
}

// 🤖 "Show Times" (the message menu, like Messages): one remembered setting
// across chats, windows and launches, observed by each row's TimesGutter. The
// rows' size never changes, so nothing re-wraps and nothing is re-measured:
// bubbles always leave the gutter free (bubbleRow).
@MainActor
final class FeedTimes: ObservableObject {
    static let shared = FeedTimes()
    private static let key = "feedShowTimes"
    @Published var shown = UserDefaults.standard.bool(forKey: FeedTimes.key)

    func toggle() {
        let next = !shown
        UserDefaults.standard.set(next, forKey: Self.key)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            shown = next
        } else {
            withAnimation(.easeOut(duration: 0.25)) { shown = next }
        }
    }
}

// Your bubbles slide left into the reserved space; everyone else's stay put.
// The time fades in at the trailing edge, in whichever gap that leaves.
struct TimesGutter: ViewModifier {
    let enabled: Bool
    let gutter: CGFloat
    let shifts: Bool
    let time: String
    func body(content: Content) -> some View {
        if enabled {
            Applied(content: content, gutter: gutter, shifts: shifts, time: time)
        } else {
            content
        }
    }

    private struct Applied: View {
        let content: Content
        let gutter: CGFloat
        let shifts: Bool
        let time: String
        @ObservedObject private var times = FeedTimes.shared
        var body: some View {
            content
                .offset(x: shifts && times.shown ? -gutter : 0)
                .overlay(alignment: .trailing) {
                    if times.shown {
                        Text(time)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .transition(.opacity.combined(with: .offset(x: gutter * 0.6)))
                    }
                }
        }
    }
}
