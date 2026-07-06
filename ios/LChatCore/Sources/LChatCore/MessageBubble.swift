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

    public init(message: ChatFeedModel.Message, showSender: Bool) {
        self.message = message
        self.showSender = showSender
    }

    public var body: some View {
        VStack(alignment: message.mine ? .trailing : .leading, spacing: 3) {
            if showSender, !message.mine, !message.name.isEmpty {
                Text(message.name)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            // Placeholder reply hint — the full quoted-reply card is its own
            // message-type step.
            if let reply = message.replyName {
                Label(reply, systemImage: "arrowshape.turn.up.left")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            bubble
            if message.edited {
                Text("edited")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
        }
    }

    private var bubble: some View {
        Text(message.text)
            .lineSpacing(2)
            .textSelection(.enabled)
            .padding(EdgeInsets(top: 9, leading: 13, bottom: 9, trailing: 13))
            .foregroundStyle(message.mine ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(shape.fill(message.mine
                ? AnyShapeStyle(Color.accentColor)
                : AnyShapeStyle(.primary.opacity(0.07))))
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
