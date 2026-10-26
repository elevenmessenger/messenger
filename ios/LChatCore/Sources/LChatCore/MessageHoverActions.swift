#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import AppKit

// A full-width wash behind Gather rows, plus (for message rows) the hover
// action chip at the row's end. Overlay-only chrome: entering a message must
// not resize the transcript or move its scroll position, and a window shows
// at most one chip. 🤖 The pointer itself is tracked ONCE per surface
// (MessageHoverTracker — put `.messageHoverSurface()` on the list's content);
// a row only reports its rect and hears whether it is the hovered one, so a
// row with no surface around it draws no hover at all.
public struct MessageRowHover: ViewModifier {
    private let enabled: Bool
    private let id: Int64
    private let actions: MessageActions?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.messageHoverTracker) private var tracker
    @State private var hovered = false
    // Outside the chip, which only exists while it shows: the open picker
    // holds the chip up after the pointer leaves for the popover.
    @State private var choosingReaction = false

    public init(enabled: Bool, id: Int64, actions: MessageActions? = nil) {
        self.enabled = enabled
        self.id = id
        self.actions = actions
    }

    public func body(content: Content) -> some View {
        if enabled, let tracker {
            let _ = Self.noteBody()
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((scheme == .dark ? Color.white : Color.black)
                    .opacity(hovered ? (scheme == .dark ? 0.03 : 0.018) : 0))
                .overlay(alignment: .topTrailing) {
                    // 🤖 Built only while it shows: every row carrying an
                    // invisible three-button chip (and its popover) was part
                    // of gather's per-row cost. The hidden chip was
                    // accessibilityHidden, so VoiceOver loses nothing; the
                    // same actions stay on the right-click menu and ⌘T.
                    if let actions, hovered || choosingReaction {
                        HoverChip(actions: actions, choosingReaction: $choosingReaction)
                            .padding(.trailing, 14)
                    }
                }
                // The rect the tracker hit-tests: this row's full-width
                // frame, in the surface's content space (stable under scroll).
                .onGeometryChange(for: CGRect.self) { $0.frame(in: tracker.space) } action: { rect in
                    tracker.setRect(rect, for: id)
                }
                .onAppear {
                    tracker.register(id) { [$hovered, $choosingReaction] change in
                        $hovered.wrappedValue = change == .entered
                        // Another message taking the hover closes this one's
                        // picker, as the old per-window selection did.
                        if change == .displaced { $choosingReaction.wrappedValue = false }
                    }
                }
                .onDisappear {
                    tracker.unregister(id)
                    hovered = false
                }
        } else {
            content
        }
    }

    #if DEBUG
    // 🤖 Hover chrome bodies run (FeedPerfGateTests): moving the pointer
    // between rows must re-run two of these — the row left, the row entered.
    nonisolated(unsafe) static var _testBodyRuns = 0
    #endif
    private static func noteBody() {
        #if DEBUG
        _testBodyRuns &+= 1
        #endif
    }
}

private struct HoverChip: View {
    // Matches the Eleven app accent asset (#5B6CFF).
    static let purple = Color(hex: 0x5B6CFF)
    static let cornerRadius: CGFloat = 8
    static let chipPadding: CGFloat = 2
    let actions: MessageActions
    @Binding var choosingReaction: Bool
    @Environment(\.colorScheme) private var scheme

    private var iconColor: Color { scheme == .dark ? Color(hex: 0xB7BDFF) : Self.purple }
    private var borderColor: Color { scheme == .dark ? Color(hex: 0x777CC0) : Self.purple }
    private var fillColor: Color { scheme == .dark ? Color(hex: 0x929AFF).opacity(0.14) : Self.purple.opacity(0.25) }
    private var hoverColor: Color { scheme == .dark ? Color(hex: 0x555FC7) : Self.purple }

    var body: some View {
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
                                in: RoundedRectangle(cornerRadius: HoverChip.cornerRadius - HoverChip.chipPadding))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(label)
            .accessibilityLabel(label)
        }
    }
}
#endif
