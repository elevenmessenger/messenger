#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI

// The Mac bubble menu, Messages-style: a real NSMenu with the Tapback emoji
// row hosted as a custom view item (NSMenuItem.view — the same trick Messages
// uses). It exists because SwiftUI's .contextMenu and selectable text can't
// coexist — the text system claims right-click for Look Up/Translate — so a
// transparent catcher overlays the bubble, passes every LEFT event through
// (drag-to-select keeps working underneath) and claims right/ctrl-click only.
struct MessageRightClick: NSViewRepresentable {
    let actions: MessageActions
    let mine: Bool
    let timestamp: String

    func makeNSView(context: Context) -> RightClickCatcher {
        let view = RightClickCatcher()
        view.makeMenu = { Self.buildMenu(actions: actions, mine: mine, timestamp: timestamp) }
        return view
    }

    func updateNSView(_ view: RightClickCatcher, context: Context) {
        view.makeMenu = { Self.buildMenu(actions: actions, mine: mine, timestamp: timestamp) }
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
