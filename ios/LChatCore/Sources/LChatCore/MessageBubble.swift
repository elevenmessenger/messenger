import SwiftUI

// The plain-text chat bubble — the first shared SwiftUI leaf view (rendered by
// the Mac debug pane now, destined for the iOS feed too; docs/native-chat.md
// "share the leaf views, specialize the container"). Visual language mirrors
// the web feed (style.css .msg .bubble): 18pt continuous corners with the
// trailing bottom corner tightened to 6pt, 9×13 padding, muted 12pt sender
// name above. Richer message types (reactions, replies, images, files) grow
// alongside this one view at a time.
public struct MessageBubble: View {
    public let message: ChatFeedModel.Message
    /// Show the sender name above the bubble (group chats, first of a run).
    public let showSender: Bool
    public let theme: ChatTheme
    /// Jump to another message (a quote's parent, or the first reply) — the
    /// container owns scrolling, the leaf just asks.
    public let onJump: ((Int64) -> Void)?

    @Environment(\.colorScheme) private var scheme

    public init(message: ChatFeedModel.Message, showSender: Bool,
                theme: ChatTheme = .classic, onJump: ((Int64) -> Void)? = nil) {
        self.message = message
        self.showSender = showSender
        self.theme = theme
        self.onJump = onJump
    }

    public var body: some View {
        VStack(alignment: message.mine ? .trailing : .leading, spacing: 3) {
            if showSender, !message.mine, !message.name.isEmpty {
                Text(message.name)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            if let reply = message.reply, reply.name != nil || reply.snippet != nil {
                replyQuote(reply)
            }
            bubble
            if !message.reactions.isEmpty {
                reactionChips
            }
            if message.edited {
                Text("edited")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
            if message.replyCount > 0 {
                repliesTag
            }
        }
    }

    // The tappable quote of the parent, above the bubble (à la Messages) —
    // style.css .reply-quote: bordered, 14pt corners, muted name + one-line
    // ellipsized snippet; tapping jumps to the quoted message.
    private func replyQuote(_ reply: ReplyRef) -> some View {
        Button {
            if let id = reply.id, id > 0 { onJump?(id) }
        } label: {
            VStack(alignment: message.mine ? .trailing : .leading, spacing: 1) {
                if let name = reply.name, !name.isEmpty {
                    Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text(reply.snippet ?? "")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: message.mine ? .trailing : .leading)
            }
            .padding(EdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // "N Replies" under a message that's been replied to — jumps to the first
    // reply (style.css .reply-count, link-coloured).
    private var repliesTag: some View {
        Button {
            if let id = message.firstReplyID { onJump?(id) }
        } label: {
            Text(message.replyCount == 1 ? "1 Reply" : "\(message.replyCount) Replies")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.accent.resolved(scheme))
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // The per-emoji tallies under the bubble, tucked toward its tail — your own
    // reaction gets the accent ring, like the web's chips.
    private var reactionChips: some View {
        HStack(spacing: 4) {
            ForEach(message.reactions, id: \.emoji) { r in
                HStack(spacing: 3) {
                    Text(r.emoji).font(.system(size: 12))
                    if r.count > 1 {
                        Text("\(r.count)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(r.isMine ? theme.accent.resolved(scheme) : .secondary)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(.background))
                .overlay(Capsule().strokeBorder(
                    r.isMine ? AnyShapeStyle(theme.accent.resolved(scheme)) : AnyShapeStyle(.quaternary),
                    lineWidth: 1))
            }
        }
        .padding(.horizontal, 8)
        // Overlap the bubble's bottom edge slightly, the web chips' posture.
        .padding(.top, -8)
    }

    private var bubble: some View {
        Text(message.text)
            .lineSpacing(2)
            .textSelection(.enabled)
            .padding(EdgeInsets(top: 9, leading: 13, bottom: 9, trailing: 13))
            .foregroundStyle(message.mine
                ? theme.bubbleMeInk.resolved(scheme)
                : theme.bubbleThemInk.resolved(scheme))
            .background(shape.fill(message.mine
                ? theme.bubbleMe.resolved(scheme)
                : theme.bubbleThem.resolved(scheme)))
            // Mac-assed timestamp: hover for the exact time instead of cluttering
            // every row (the web shows time on demand too).
            .help(Date(timeIntervalSince1970: TimeInterval(message.at))
                .formatted(date: .abbreviated, time: .shortened))
    }

    // The web bubble's signature shape: fully rounded except the corner that
    // points at the sender (me → bottom-right, them → bottom-left).
    private var shape: UnevenRoundedRectangle {
        let r: CGFloat = 18, tail: CGFloat = 6
        return UnevenRoundedRectangle(
            cornerRadii: .init(
                topLeading: r,
                bottomLeading: message.mine ? r : tail,
                bottomTrailing: message.mine ? tail : r,
                topTrailing: r
            ),
            style: .continuous
        )
    }
}
