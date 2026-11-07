#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import AppKit

// 🤖 ONE pointer tracker per scrolling message surface (the Mac feed, the
// docked reply-thread pane) instead of one per row. Gather's row hover used
// to give every row its own NSViewRepresentable tracking view — three per
// bubble row (the wash, the message, the chip) — and SwiftUI syncs every
// representable on every layout commit, so the theme cost ~2× classic on
// every feed trigger, even a keystroke (docs/performance.md, "What the data
// says about the gather theme"). Now the surface carries a single AppKit
// view, each row reports its rect, and the tracker maps the pointer to a row:
// moving between rows flips two rows' @State, nothing else.
//
// Why AppKit at all, not SwiftUI's onHover: a native tracking area still sees
// enter/move/exit while selectable text or the bubble's right-click catcher
// owns the hit-tested view, and it never consumes a click (hitTest → nil),
// so text selection, attachment clicks and the context menu are untouched.
//
// Row rects live in the surface's CONTENT space (`space`, anchored on the
// view the tracking view backs), so scrolling never changes them; a scroll
// under a still pointer just re-reads where the pointer now sits.
@MainActor
public final class MessageHoverTracker: ObservableObject {
    // What a row hears when the hover moves. `displaced` = another row (in
    // this surface or another surface of the window) took the hover — the
    // old per-row selection's "someone else claimed it", which also closes
    // an open reaction picker; `left` = the pointer simply went away.
    enum Change { case entered, left, displaced }

    // Rects and callbacks only — not @Published: hover must never invalidate
    // the surface (see FrameStore in NativeFeedView for the same idiom).
    private(set) var rows: [Int64: CGRect] = [:]
    private var listeners: [Int64: (Change) -> Void] = [:]
    private(set) var hovered: Int64?
    // The pointer in content space while it is over the surface, so a row
    // above it changing height re-reads which row is now under it.
    private var lastPoint: CGPoint?

    // One hovered row per WINDOW, like the old per-row selection: exit events
    // go missing on fast moves, so entering the reply pane must clear the
    // feed's hover without waiting for the feed's exit.
    private static let owners = NSMapTable<NSWindow, MessageHoverTracker>.weakToWeakObjects()

    public init() {}

    var space: NamedCoordinateSpace { .named(ObjectIdentifier(self)) }

    func register(_ id: Int64, onChange: @escaping (Change) -> Void) {
        listeners[id] = onChange
        if hovered == id { onChange(.entered) }
    }

    func unregister(_ id: Int64) {
        listeners.removeValue(forKey: id)
        rows.removeValue(forKey: id)
        if hovered == id { hovered = nil }
    }

    func setRect(_ rect: CGRect, for id: Int64) {
        rows[id] = rect
        if let lastPoint { setHovered(row(at: lastPoint), displacing: false) }
    }

    // The tracking view's one entry point: the pointer at `point` (content
    // space), or nil once it has left the surface.
    func pointer(at point: CGPoint?, in window: NSWindow?) {
        lastPoint = point
        let id = point.flatMap(row(at:))
        if id != nil, let window { claim(window) }
        setHovered(id, displacing: true)
    }

    /// 🤖 For a surface that hit-tests its own rows (the Mac feed's AppKit
    /// table, whose rows live in separate hosting views and so share no
    /// coordinate space with a tracking view): the row under the pointer, or
    /// nil once it has left. Rows still register; they need no rects.
    public func pointerOverRow(_ id: Int64?, in window: NSWindow?) {
        lastPoint = nil
        if id != nil, let window { claim(window) }
        setHovered(id, displacing: true)
    }

    func row(at point: CGPoint) -> Int64? {
        rows.first { $0.value.contains(point) }?.key
    }

    private func claim(_ window: NSWindow) {
        if let previous = Self.owners.object(forKey: window), previous !== self {
            previous.lastPoint = nil
            previous.setHovered(nil, displacing: true, byAnotherSurface: true)
        }
        Self.owners.setObject(self, forKey: window)
    }

    // `displacing`: a move the reader made (pointer, scroll), as opposed to
    // the rows reflowing under a still pointer — only the former closes the
    // old row's open reaction picker, and only when something else took over.
    private func setHovered(_ id: Int64?, displacing: Bool, byAnotherSurface: Bool = false) {
        guard id != hovered else { return }
        let old = hovered
        hovered = id
        let taken = displacing && (id != nil || byAnotherSurface)
        if let old { listeners[old]?(taken ? .displaced : .left) }
        if let id { listeners[id]?(.entered) }
    }

    // ---- the surface ---------------------------------------------------------

    struct Surface: ViewModifier {
        @StateObject private var tracker = MessageHoverTracker()
        @Environment(\.messageHoverActive) private var active

        func body(content: Content) -> some View {
            content
                // Behind the rows, sized to the content the rects are
                // measured against — `space` names this same frame.
                .background(TrackingRegion(tracker: tracker, active: active))
                .coordinateSpace(tracker.space)
                .environment(\.messageHoverTracker, tracker)
        }
    }

    private struct TrackingRegion: NSViewRepresentable {
        let tracker: MessageHoverTracker
        let active: Bool
        func makeNSView(context: Context) -> TrackingView { TrackingView(tracker: tracker) }
        func updateNSView(_ view: TrackingView, context: Context) {
            view.tracker = tracker
            view.active = active
        }
    }

    final class TrackingView: NSView {
        weak var tracker: MessageHoverTracker?
        // 🤖 False for a surface that is mounted but not the one on screen:
        // RootView keeps visited spaces alive at opacity 0 in one ZStack, so
        // their feeds' tracking views sit at the same frame as the visible
        // one and receive the very same events — and would claim the
        // window's one hover from it. Off = deaf, and any hover dropped.
        var active = true {
            didSet { if !active, oldValue { tracker?.pointer(at: nil, in: nil) } }
        }
        private var area: NSTrackingArea?
        private weak var observedClip: NSClipView?
        // Where the pointer rests when nothing is moving it — read after a
        // scroll. nil = don't track: an inactive window (the tracking area is
        // .activeInKeyWindow, and the wheel scrolls inactive windows too) or a
        // drag in progress (the area has no .enabledDuringMouseDrag either).
        // A var so the in-process harness can stand in for a real pointer.
        var stillPointer: (NSWindow) -> NSPoint? = { window in
            guard window.isKeyWindow, NSEvent.pressedMouseButtons == 0 else { return nil }
            return window.mouseLocationOutsideOfEventStream
        }

        init(tracker: MessageHoverTracker) {
            self.tracker = tracker
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        deinit { NotificationCenter.default.removeObserver(self) }

        // SwiftUI's space is top-left; so are the rects.
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil)
            addTrackingArea(area)
            self.area = area
        }

        override func mouseEntered(with event: NSEvent) { track(event.locationInWindow) }
        override func mouseMoved(with event: NSEvent) { track(event.locationInWindow) }
        override func mouseExited(with event: NSEvent) {
            if active { tracker?.pointer(at: nil, in: window) }
        }

        private func track(_ windowPoint: NSPoint) {
            guard active else { return }
            tracker?.pointer(at: convert(windowPoint, from: nil), in: window)
        }

        // Content scrolling under a still pointer moves no mouse, so no
        // tracking event fires: watch the scroll view's clip instead (wheel,
        // momentum and programmatic scrolls all move its bounds).
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observedClip {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification,
                                                          object: observedClip)
            }
            observedClip = window == nil ? nil : enclosingScrollView?.contentView
            if let clip = observedClip {
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(clipScrolled),
                                                       name: NSView.boundsDidChangeNotification,
                                                       object: clip)
            }
        }

        var observesScrolling: Bool { observedClip != nil }

        @objc func clipScrolled() {
            guard active, let window, let tracker else { return }
            guard let at = stillPointer(window) else { return }
            let point = convert(at, from: nil)
            tracker.pointer(at: visibleRect.contains(point) ? point : nil, in: window)
        }
    }
}

private struct MessageHoverTrackerKey: EnvironmentKey {
    static let defaultValue: MessageHoverTracker? = nil
}

private struct MessageHoverActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var messageHoverTracker: MessageHoverTracker? {
        get { self[MessageHoverTrackerKey.self] }
        set { self[MessageHoverTrackerKey.self] = newValue }
    }

    var messageHoverActive: Bool {
        get { self[MessageHoverActiveKey.self] }
        set { self[MessageHoverActiveKey.self] = newValue }
    }
}

public extension View {
    // 🤖 Whether hover surfaces under here track the pointer at all — false
    // for a mounted-but-hidden pane (see TrackingView.active). Environment,
    // so a container sets it once and every surface inside (the feed, its
    // reply-thread pane) follows.
    func messageHoverActive(_ active: Bool) -> some View {
        environment(\.messageHoverActive, active)
    }

    // 🤖 Hands rows a tracker that something else drives (pointerOverRow) —
    // for rows hosted outside the surface's SwiftUI tree, like table cells.
    func messageHoverTracker(_ tracker: MessageHoverTracker) -> some View {
        environment(\.messageHoverTracker, tracker)
    }

    // 🤖 Marks a scrolling list's CONTENT as one hover surface: put it on the
    // stack inside the ScrollView (so the tracking view scrolls with the rows
    // and sees the clip view); MessageRowHover rows inside it report to it.
    func messageHoverSurface() -> some View {
        modifier(MessageHoverTracker.Surface())
    }
}
#endif
