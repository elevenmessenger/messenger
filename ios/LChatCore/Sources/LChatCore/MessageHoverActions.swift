#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import AppKit

// Overlay-only chrome: entering a message must not resize the transcript or
// move its scroll position. Each window allows only one active chip.
struct MessageHoverActions: ViewModifier {
    // Matches the Eleven app accent asset (#5B6CFF).
    private static let purple = Color(hex: 0x5B6CFF)
    private static let cornerRadius: CGFloat = 8
    private static let chipPadding: CGFloat = 2
    let actions: MessageActions
    var enabled = true
    var rowLayout = false
    @Environment(\.colorScheme) private var scheme
    @StateObject private var selection = MessageHoverSelection()
    @State private var overMessage = false
    @State private var overChip = false
    @State private var choosingReaction = false

    private var iconColor: Color { scheme == .dark ? Color(hex: 0xB7BDFF) : Self.purple }
    private var borderColor: Color { scheme == .dark ? Color(hex: 0x777CC0) : Self.purple }
    private var fillColor: Color { scheme == .dark ? Color(hex: 0x929AFF).opacity(0.14) : Self.purple.opacity(0.25) }
    private var hoverColor: Color { scheme == .dark ? Color(hex: 0x555FC7) : Self.purple }

    private var visible: Bool { selection.active && (overMessage || overChip || choosingReaction) }

    func body(content: Content) -> some View {
        if enabled {
            content
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: 0) {
                        if let reply = actions.onReply {
                            actionButton("Reply", symbol: "arrowshape.turn.up.left", action: reply)
                        }
                        if let replyInThread = actions.onReplyInThread {
                            actionButton("Reply in thread", symbol: "bubble.left.and.bubble.right",
                                         action: replyInThread)
                        }
                        if let react = actions.onReact {
                            actionButton("Add reaction", symbol: "face.smiling") {
                                choosingReaction = true
                            }
                            .popover(isPresented: $choosingReaction, arrowEdge: .top) {
                                HStack(spacing: 4) {
                                    ForEach(ChatFeedModel.allowedReactions, id: \.self) { base in
                                        let emoji = EmojiSkinTone.preferred.applying(to: base)
                                        Button {
                                            choosingReaction = false
                                            react(emoji)
                                        } label: {
                                            Text(emoji).font(.system(size: 22))
                                                .frame(width: 34, height: 34)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("React with \(emoji)")
                                    }
                                }
                                .padding(8)
                            }
                        }
                    }
                    .padding(Self.chipPadding)
                    .background(fillColor, in: RoundedRectangle(cornerRadius: Self.cornerRadius))
                    .overlay(RoundedRectangle(cornerRadius: Self.cornerRadius)
                        .strokeBorder(borderColor, lineWidth: 1)
                        .allowsHitTesting(false))
                    .contentShape(Rectangle())
                    .fixedSize()
                    .padding(.trailing, rowLayout ? 14 : 0)
                    // Attach before offset so tracking follows the visible chip,
                    // including the part above the message's original bounds.
                    .background(MessageHoverRegion(onHoverInWindow: { updateHover($0, chip: true, window: $1) }))
                    // Overlap the top edge slightly so there is no dead gap when
                    // moving from the message into its chip.
                    .offset(y: rowLayout ? 0 : -18)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
                }
                .background(MessageHoverRegion(onHoverInWindow: { updateHover($0, chip: false, window: $1) }))
                .onChange(of: selection.active) { _, active in
                    if !active { overMessage = false; overChip = false; choosingReaction = false }
                }
                .onChange(of: choosingReaction) { _, choosing in
                    if !choosing && !overMessage && !overChip { selection.release() }
                }
                .onDisappear { selection.release(); overMessage = false; overChip = false }
        } else {
            content
        }
    }

    private func actionButton(_ label: String, symbol: String,
                              action: @escaping () -> Void) -> some View {
        HoverActionButton(label: label, symbol: symbol, action: action,
                          iconColor: iconColor, hoverColor: hoverColor)
    }

    private struct HoverActionButton: View {
        let label: String
        let symbol: String
        let action: () -> Void
        let iconColor: Color
        let hoverColor: Color
        @State private var hovered = false

        var body: some View {
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hovered ? Color.white : iconColor)
                    .frame(width: 24, height: 22)
                    .background(hovered ? hoverColor : .clear,
                                in: RoundedRectangle(cornerRadius: MessageHoverActions.cornerRadius - MessageHoverActions.chipPadding))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(label)
            .accessibilityLabel(label)
        }
    }

    private func updateHover(_ inside: Bool, chip: Bool, window: NSWindow) {
        // Invisible chips must not claim hover from the row beneath them.
        if chip && !selection.active { return }
        if inside { selection.claim(in: window) }
        if chip { overChip = inside } else { overMessage = inside }
        if !overMessage && !overChip && !choosingReaction { selection.release() }
    }

}
// Only the previous and next chip update; hovering never invalidates every
// message in the feed. Weak keys/values avoid retaining windows or rows.
@MainActor
final class MessageHoverSelection: ObservableObject {
    private static let owners = NSMapTable<NSWindow, MessageHoverSelection>.weakToWeakObjects()
    @Published private(set) var active = false
    private weak var window: NSWindow?

    func claim(in window: NSWindow) {
        if let previous = Self.owners.object(forKey: window), previous !== self {
            previous.active = false
        }
        self.window = window
        Self.owners.setObject(self, forKey: window)
        if !active { active = true }
    }

    func release() {
        if let window, Self.owners.object(forKey: window) === self {
            Self.owners.removeObject(forKey: window)
        }
        if active { active = false }
    }
}

// A full-width wash behind Gather rows, independent of the smaller action
// chip. Native tracking leaves text selection and attachment clicks intact.
public struct MessageRowHover: ViewModifier {
    private let enabled: Bool
    private let actions: MessageActions?
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    public init(enabled: Bool, actions: MessageActions? = nil) {
        self.enabled = enabled
        self.actions = actions
    }

    public func body(content: Content) -> some View {
        if enabled {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((scheme == .dark ? Color.white : Color.black)
                    .opacity(hovered ? (scheme == .dark ? 0.03 : 0.018) : 0))
                .background(MessageHoverRegion { hovered = $0 })
                .onDisappear { hovered = false }
                .modifier(RowActions(actions: actions))
        } else {
            content
        }
    }

    private struct RowActions: ViewModifier {
        let actions: MessageActions?
        func body(content: Content) -> some View {
            if let actions {
                content.modifier(MessageHoverActions(actions: actions, rowLayout: true))
            } else {
                content
            }
        }
    }

}

// Native tracking areas receive enter/exit even when selectable text or a
// right-click catcher owns the hit-tested view. They never consume clicks.
struct MessageHoverRegion: NSViewRepresentable {
    private let onHover: (Bool) -> Void
    private let onHoverInWindow: ((Bool, NSWindow) -> Void)?

    init(onHover: @escaping (Bool) -> Void) {
        self.onHover = onHover
        onHoverInWindow = nil
    }

    init(onHoverInWindow: @escaping (Bool, NSWindow) -> Void) {
        onHover = { _ in }
        self.onHoverInWindow = onHoverInWindow
    }

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHover = { [weak view] inside in
            onHover(inside)
            if let window = view?.window { onHoverInWindow?(inside, window) }
        }
    }

    final class TrackingView: NSView {
        var onHover: ((Bool) -> Void)?
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil)
            addTrackingArea(area)
            self.area = area
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
