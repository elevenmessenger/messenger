#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI

// The Mac bubble menu, Messages-style: a real NSMenu whose Tapback emoji row
// is a macOS 14 palette submenu (see buildMenu). It exists because SwiftUI's
// .contextMenu and selectable text can't
// coexist — the text system claims right-click for Look Up/Translate — so a
// transparent catcher overlays the bubble, passes every LEFT event through
// (drag-to-select keeps working underneath) and claims right/ctrl-click only.
struct MessageRightClick: NSViewRepresentable {
    let id: Int64
    let actions: MessageActions
    let mine: Bool
    let timestamp: String

    func makeNSView(context: Context) -> RightClickCatcher {
        let view = RightClickCatcher()
        wire(view, context: context)
        return view
    }

    func updateNSView(_ view: RightClickCatcher, context: Context) {
        wire(view, context: context)
    }

    // The catcher carries what it needs to pop the menu on its own — from a
    // right-click, or from ⌘T reaching it through the surrounding surface's
    // MessageMenuScope (issue #392).
    private func wire(_ view: RightClickCatcher, context: Context) {
        view.makeMenu = { Self.buildMenu(actions: actions, mine: mine, timestamp: timestamp) }
        let scope = context.environment.messageMenuScope
        scope?.register(id, view)
        // 🤖 A row can be built before it's in a window (the Mac table measures
        // with the host that becomes its cell): claim the id when it lands.
        view.onMovedToWindow = { [weak view] in if let view { scope?.register(id, view) } }
    }

    static func buildMenu(actions: MessageActions, mine: Bool, timestamp: String) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if let react = actions.onReact {
            // The Tapback row, as a macOS 14 PALETTE submenu: presentation
            // style .palette lays its items out in a horizontal strip, and —
            // the whole point — they are ORDINARY menu items rather than a
            // hosted custom view. So AppKit treats them like any other item:
            // ← → walk along the row, Return picks, and 1…6 fire as bare key
            // equivalents. A custom-view row could never take a key at all
            // (proven: AppKit skips view-bearing items when matching), which
            // is why the emoji are rasterised into image labels here exactly
            // as the SwiftUI ControlGroup palette does on iOS.
            let palette = NSMenu()
            palette.presentationStyle = .palette
            for (index, base) in ChatFeedModel.allowedReactions.enumerated() {
                let emoji = EmojiSkinTone.preferred.applying(to: base)
                let item = ClosureMenuItem(title: emoji, handler: { react(emoji) })
                item.image = MessageBubble.emojiImage(emoji)
                item.keyEquivalent = "\(index + 1)"
                // A BARE digit: ⌘1…⌘9 already switch spaces. A palette has no
                // shortcut column, so the number never shows — it just works.
                item.keyEquivalentModifierMask = []
                palette.addItem(item)
            }
            let row = NSMenuItem()
            row.submenu = palette
            menu.addItem(row)
            menu.addItem(.separator())
        }
        if let reply = actions.onReply {
            menu.addItem(ClosureMenuItem(title: "Reply…", handler: reply))
        }
        // Right after Reply, as on the web — the label alone tells them apart
        // (the Mac menu carries no glyphs, so there's nothing icon-only here).
        if let inThread = actions.onReplyInThread {
            menu.addItem(ClosureMenuItem(title: "Reply in Thread…", handler: inThread))
        }
        // Only when there IS an inline chain under this message to move — the
        // same gate the SwiftUI menu uses, so the two can't offer different
        // things on the same bubble.
        if let convert = actions.onConvertToThread {
            menu.addItem(ClosureMenuItem(title: "Convert to Thread…", handler: convert))
        }
        if let copy = actions.onCopy {
            menu.addItem(ClosureMenuItem(title: "Copy", handler: copy))
        }
        if actions.canEditLive?() ?? actions.canEdit, let edit = actions.onEdit {
            menu.addItem(ClosureMenuItem(title: "Edit…", handler: edit))
        }
        if let mute = actions.onMutePerson {
            menu.addItem(ClosureMenuItem(title: actions.mutePersonTitle, handler: mute))
        }
        if let report = actions.onReport {
            menu.addItem(ClosureMenuItem(title: "Report", handler: report))
        }
        if mine, let delete = actions.onDelete {
            menu.addItem(.separator())
            let item = ClosureMenuItem(title: "Delete…", handler: delete)
            item.attributedTitle = NSAttributedString(
                string: "Delete…",
                attributes: [.foregroundColor: NSColor.systemRed,
                             .font: NSFont.menuFont(ofSize: 0)])
            menu.addItem(item)
        }
        if let toggleTimes = actions.onToggleTimes {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(title: (actions.timesShownLive?() ?? actions.timesShown) ? "Hide Times" : "Show Times",
                                         handler: toggleTimes))
        }
        return menu
    }
}

// Passes left events through to whatever is beneath (the selectable Text) and
// only exists, hit-testing-wise, for right/ctrl-clicks.
final class RightClickCatcher: NSView {
    var makeMenu: (() -> NSMenu)?
    var onMovedToWindow: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onMovedToWindow?() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)) else { return nil }
        guard let event = NSApp.currentEvent else { return nil }
        switch event.type {
        case .rightMouseDown, .rightMouseUp:
            return self
        case .leftMouseDown where event.modifierFlags.contains(.control):
            return self // ctrl-click is a context click too
        default:
            return nil // left clicks/drags belong to the text underneath
        }
    }

    override func rightMouseDown(with event: NSEvent) { pop(event) }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { pop(event) }
    }

    private func pop(_ event: NSEvent) {
        guard let menu = makeMenu?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // ⌘T's entry (issue #392): the SAME menu a right-click gives, hung off the
    // bubble's bottom-left instead of the pointer, so the Tapback row lands
    // right under the message.
    func popFromKeyboard() {
        guard let menu = makeMenu?() else { return }
        menu.popUp(positioning: nil, at: .zero, in: self)
    }
}

// 🤖 One feed surface's message menus, addressed by message id — how ⌘T
// reaches the right bubble's catcher without a global registry that two
// mounted panes (or a feed and its open reply-thread view) could collide in.
// Handed down the Environment, so MessageBubble's call sites are untouched.
@MainActor
public final class MessageMenuScope {
    private struct Weak { weak var view: RightClickCatcher? }
    private var catchers: [Int64: Weak] = [:]

    public init() {}

    func register(_ id: Int64, _ view: RightClickCatcher) {
        // 🤖 A windowless catcher (a row being measured) never displaces the
        // one a reader can see.
        if view.window == nil, let live = catchers[id]?.view, live.window != nil { return }
        catchers[id] = Weak(view: view)
    }

    #if DEBUG
    func _testCatcher(for id: Int64) -> RightClickCatcher? { catchers[id]?.view }
    #endif

    /// Pop the message menu for `id` exactly as a right-click would.
    /// False when that message has no catcher on screen — it scrolled out of
    /// the lazy stack, or it's an action line, which has no menu at all.
    @discardableResult
    public func popUpMenu(for id: Int64) -> Bool {
        // Rows are recycled constantly; prune on the way past rather than
        // asking every torn-down bubble to unregister itself.
        catchers = catchers.filter { $0.value.view?.window != nil }
        guard let view = catchers[id]?.view else { return false }
        view.popFromKeyboard()
        return true
    }
}

private struct MessageMenuScopeKey: EnvironmentKey {
    static let defaultValue: MessageMenuScope? = nil
}

public extension EnvironmentValues {
    /// The surface whose message menus ⌘T can open (nil = no keyboard route).
    var messageMenuScope: MessageMenuScope? {
        get { self[MessageMenuScopeKey.self] }
        set { self[MessageMenuScopeKey.self] = newValue }
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("unused") }

    @objc private func fire() { handler() }
}

#endif
