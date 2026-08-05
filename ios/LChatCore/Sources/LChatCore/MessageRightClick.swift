#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI
import os

// The Mac bubble menu, Messages-style: a real NSMenu with the Tapback emoji
// row hosted as a custom view item (NSMenuItem.view — the same trick Messages
// uses). It exists because SwiftUI's .contextMenu and selectable text can't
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
        view.react = actions.onReact
        context.environment.messageMenuScope?.register(id, view)
    }

    static func buildMenu(actions: MessageActions, mine: Bool, timestamp: String) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if let react = actions.onReact {
            let item = NSMenuItem()
            // [weak menu]: menu → item → hosting view → row → closure → menu
            // is otherwise a closed strong cycle, leaking one menu (and its
            // captured actions) per right-click.
            let row = ReactionRow(onReact: { [weak menu] emoji in
                menu?.cancelTracking()
                react(emoji)
            })
            let host = NSHostingView(rootView: row)
            host.frame = NSRect(x: 0, y: 0, width: 6 * 38 + 16, height: 42)
            item.view = host
            menu.addItem(item)
            menu.addItem(.separator())
        }
        if let reply = actions.onReply {
            menu.addItem(ClosureMenuItem(title: "Reply…", handler: reply))
        }
        if let copy = actions.onCopy {
            menu.addItem(ClosureMenuItem(title: "Copy", handler: copy))
        }
        if actions.canEdit, let edit = actions.onEdit {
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
            menu.addItem(ClosureMenuItem(title: actions.timesShown ? "Hide Times" : "Show Times",
                                         handler: toggleTimes))
        }
        return menu
    }
}

// Passes left events through to whatever is beneath (the selectable Text) and
// only exists, hit-testing-wise, for right/ctrl-clicks.
final class RightClickCatcher: NSView {
    var makeMenu: (() -> NSMenu)?
    // The reaction toggle, kept beside makeMenu so the popped menu can bind
    // 1…6 to it (ReactionMenuKeys).
    var react: ((String) -> Void)?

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
        present { menu in NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }

    // ⌘T's entry (issue #392): the SAME menu a right-click gives, hung off the
    // bubble's bottom-left instead of the pointer, so the Tapback row lands
    // right under the message.
    func popFromKeyboard() {
        present { menu in menu.popUp(positioning: nil, at: .zero, in: self) }
    }

    // Both routes arm 1…6 for the menu's whole life. The presenting call
    // BLOCKS for the duration of menu tracking, so the local `keys` holds the
    // (weakly-referenced) delegate up the entire time and the defer tears the
    // arming down the instant tracking ends.
    private func present(_ show: (NSMenu) -> Void) {
        guard let menu = makeMenu?() else { return }
        let keys = react.map { ReactionMenuKeys(menu: menu, react: $0) }
        menu.delegate = keys
        defer { keys?.stop() }
        show(menu)
    }
}

// 🤖 The number keys on an open message menu (issue #392): while the menu is
// up, 1…6 fire the six reactions — however the menu was opened, which is why
// this lives with the menu rather than with ⌘T.
//
// It arms TWO routes on purpose, because which one AppKit honours inside a
// tracking menu is not something the documentation settles:
//
//   • the NSMenuDelegate key-equivalent hook, which AppKit consults when it
//     matches a key against a menu without building its items; and
//   • a local NSEvent monitor, which is the ordinary way to claim a key ahead
//     of the first responder — but which is widely held not to fire during
//     menu tracking, since that runs its own event loop rather than going
//     through NSApplication.sendEvent.
//
// Whichever lands first wins and the other is a no-op (`fired`), and each logs
// which one it was, so the loser can be deleted once a real keypress has said.
@MainActor
final class ReactionMenuKeys: NSObject, NSMenuDelegate {
    private static let log = Logger(subsystem: "com.elevenmessenger.core", category: "menukeys")

    private weak var menu: NSMenu?
    private let react: (String) -> Void
    private var monitor: Any?
    // The digit the delegate hook matched, handed to the action it names.
    private var pending: Int?
    // One reaction per opening: the two routes must not both land.
    private var fired = false

    init(menu: NSMenu, react: @escaping (String) -> Void) {
        self.menu = menu
        self.react = react
        super.init()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let index = Self.digit(in: event) else { return event }
            self.fire(index, via: "event monitor")
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent,
                              target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool {
        guard let index = Self.digit(in: event) else { return false }
        pending = index
        target.pointee = self
        action.pointee = #selector(performPending)
        return true
    }

    @objc private func performPending() {
        guard let index = pending else { return }
        pending = nil
        fire(index, via: "menu delegate")
    }

    private func fire(_ index: Int, via route: String) {
        guard !fired else { return }
        fired = true
        Self.log.info("reaction key \(index, privacy: .public) via \(route, privacy: .public)")
        menu?.cancelTracking()
        react(ChatFeedModel.allowedReactions[index - 1])
    }

    // A bare digit in range — never a shortcut (⌘1 switches spaces), and never
    // shift/option's punctuation.
    private static func digit(in event: NSEvent) -> Int? {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let key = event.charactersIgnoringModifiers, let index = Int(key),
              index >= 1, index <= ChatFeedModel.allowedReactions.count else { return nil }
        return index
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
        catchers[id] = Weak(view: view)
    }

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

// The Tapback-style row: the six-emoji allowlist, hover-highlighted circles.
private struct ReactionRow: View {
    let onReact: (String) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ChatFeedModel.allowedReactions, id: \.self) { emoji in
                ReactionButton(emoji: emoji) { onReact(emoji) }
            }
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
    }

    private struct ReactionButton: View {
        let emoji: String
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                Text(emoji)
                    .font(.system(size: 22))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(hovering ? Color.primary.opacity(0.12) : .clear))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .scaleEffect(hovering ? 1.15 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: hovering)
        }
    }
}
#endif
