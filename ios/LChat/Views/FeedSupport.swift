import LChatCore
import SwiftUI
import UIKit

// The feed's shared vocabulary — the row views and the seams between the
// chat screen and its container (StockChatFeed). Split out of the retired
// flipped-container file when the 2026-07-20 rewrite settled on the stock,
// measured, real-safe-area shape.

// The cross-row interaction state the old container held as screen @State.
// It lives in ONE observable object that only the row views (and the reply
// thread's bubbles) observe — the screen deliberately does NOT, so a 60Hz
// swipe drag re-renders the visible cells and nothing else.
@MainActor
final class FeedInteraction: ObservableObject {
    // The times peek: dragging left slides every row's time in together.
    @Published var timesReveal: CGFloat = 0
    // Swipe-right quick-reply: the dragged bubble's offset, by message id.
    @Published var replyDrag: [Int64: CGFloat] = [:]
    // The jump wave target (the Mac feed's Minion); tick retriggers same-id.
    @Published var danceID: Int64?
    @Published var danceTick = 0
    // The attachment currently downloading + its 0…1 progress — drives the
    // video card's radial ring and the file chip's. One at a time is enforced
    // by the callers (a given attachment is either a video or a file).
    @Published var blobDownload: (id: String, progress: Double)?
    // Threshold haptic latch for the reply swipe — no render effect.
    var replyArmed = false
}

// Everything a row needs from the screen, resolved at configure time. Plain
// values + closures; rows never observe the model (that per-publish whole-feed
// re-render was the 34-88ms stall the old container's comments document).
struct FeedHooks {
    var isGroup: Bool
    var themeName: String
    var chatFontSize: CGFloat
    var senderName: (ChatFeedModel.Message) -> String
    var foldsAsMuted: (ChatFeedModel.Message) -> Bool
    var revealMuted: (Int64) -> Void
    var actions: (ChatFeedModel.Message) -> MessageActions
    var onJump: (Int64) -> Void
    var onOpenThread: (Int64) -> Void
    var blobSource: (Attachment) -> AvatarSource?
    var onImageTap: (Attachment, PlatformImage, CGRect) -> Void
    var onFileTap: (Attachment) -> Void
    var onVideoTap: (Attachment, CGRect) -> Void
    var unfurl: (URL) async -> LinkPreview?
    // Synchronous unfurl-cache peek — height pre-measurement must see an
    // already-resolved card (.some(nil) = known-empty; nil = not fetched).
    var peekUnfurl: (URL) -> LinkPreview?? = { _ in nil }
    var startReply: (ChatFeedModel.Message) -> Void
}

// What a feed container owes the screen: the two scroll verbs.
@MainActor
protocol FeedScrolling: AnyObject {
    func pinToBottom(animated: Bool)
    func scrollTo(id: Int64)
}

// The screen's handle on the scroll position — jump-to-latest, quote jumps,
// the search-hit jump. A thin command surface; the container owns the math.
@MainActor
final class FeedScrollController {
    weak var target: (any FeedScrolling)?
    func scrollToBottom(animated: Bool) { target?.pinToBottom(animated: animated) }
    func scrollTo(id: Int64) { target?.scrollTo(id: id) }
}

// Observes the shared interaction state on behalf of a subtree whose owner
// deliberately doesn't (NativeChatScreen holds FeedInteraction as plain
// @State so drags never re-render the whole screen; the reply-thread
// overlay's bubbles still need live download progress).
struct FeedInteractionReader<Content: View>: View {
    @ObservedObject var interaction: FeedInteraction
    @ViewBuilder let content: (FeedInteraction) -> Content
    var body: some View { content(interaction) }
}

struct FeedMessageRow: View {
    let message: ChatFeedModel.Message
    let previous: ChatFeedModel.Message?
    let hooks: FeedHooks
    @ObservedObject var interaction: FeedInteraction
    // Ladder rung 4 drops the long-press menu/actions; 0 (full) includes it.
    var includeActions = true

    static let timesGutter: CGFloat = 64

    var body: some View {
        let sep = timeSeparator(at: message.at, previous: previous?.at)
        let startsRun = sep != nil || !ChatFeedModel.sameSender(previous, message)
        return VStack(spacing: 0) {
            if let sep {
                separator(sep, at: message.at)
            }
            if message.action {
                Text(message.text)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 14)
            } else if hooks.foldsAsMuted(message) {
                // A muted member's message (#578): the quiet stub, revealed
                // per-message for the session. Always a "them" row.
                HStack(spacing: 0) {
                    MutedMessageStub { hooks.revealMuted(message.id) }
                    Spacer(minLength: 40)
                }
                .padding(EdgeInsets(top: startsRun ? 10 : 3, leading: 12,
                                    bottom: 3, trailing: 12))
            } else {
                bubbleRow(startsRun: startsRun)
            }
        }
    }

    private func bubbleRow(startsRun: Bool) -> some View {
        HStack(spacing: 0) {
            if message.mine { Spacer(minLength: 40) }
            MessageBubble(message: message, showSender: hooks.isGroup && startsRun,
                          senderName: hooks.senderName(message),
                          theme: .named(hooks.themeName),
                          onJump: hooks.onJump,
                          onOpenThread: hooks.onOpenThread,
                          blobSource: hooks.blobSource,
                          onImageTap: hooks.onImageTap,
                          onFileTap: hooks.onFileTap,
                          onVideoTap: hooks.onVideoTap,
                          downloading: interaction.blobDownload,
                          actions: includeActions ? hooks.actions(message) : nil,
                          unfurl: hooks.unfurl,
                          peekUnfurl: hooks.peekUnfurl)
                .environment(\.chatFontSize, hooks.chatFontSize)
            if !message.mine { Spacer(minLength: 40) }
        }
        // Web-parity breathing room: a touch more air between bubbles,
        // more still at run starts.
        .padding(EdgeInsets(top: startsRun ? 10 : 3, leading: 12,
                            bottom: 3, trailing: 12))
        // Swipe-right quick-reply: the bubble follows the finger, a
        // reply arrow fades in behind it, and a past-threshold release
        // starts the reply (the web's touch gesture). Mine-side
        // bubbles also shift left with the times peek.
        .offset(x: (interaction.replyDrag[message.id] ?? 0)
                    - (message.mine ? interaction.timesReveal : 0))
        .overlay(alignment: .leading) {
            let drag = interaction.replyDrag[message.id] ?? 0
            if drag > 0 {
                // REVEALED by the swipe: the arrow rides in from behind the
                // bubble's edge, tracking the finger — not parked at the
                // margin waiting.
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(drag >= 40 ? AnyShapeStyle(.tint)
                                                : AnyShapeStyle(.tertiary))
                    .opacity(Double(min(1, drag / 44)))
                    .scaleEffect(drag >= 40 ? 1 : 0.7 + 0.3 * min(1, drag / 40))
                    .offset(x: drag - 40)
                    .allowsHitTesting(false)
            }
        }
        // The times peek (Messages): dragging left slides a time in at
        // the trailing edge — landing INSIDE the viewport with a
        // margin — springing back on release. Built only while a drag
        // is revealing it: chatTime's ICU formatting for every row on
        // every body eval is pure waste the other 99% of the time.
        .overlay(alignment: .trailing) {
            if interaction.timesReveal > 0 {
                Text(chatTime(message.at))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .padding(.trailing, 10)
                    .offset(x: max(0, Self.timesGutter - interaction.timesReveal))
                    .opacity(interaction.timesReveal / Self.timesGutter)
                    .allowsHitTesting(false)
                    // Removal rides the release spring, so letting go
                    // still slides the times away instead of blinking.
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .simultaneousGesture(rowSwipe)
        .clipped()
        // The jump wave, applied AFTER .clipped() so the wag never
        // beheads at the row edge (shared keyframes: JumpWave in core).
        .jumpWave(on: message.id == interaction.danceID, tick: interaction.danceTick)
    }

    // One horizontal drag, two meanings: rightward on a bubble = quick-reply
    // (with a haptic at the threshold), leftward = peek the times. Vertical
    // drags stay the scroll's.
    private var rowSwipe: some Gesture {
        // A higher engage distance + stronger horizontal dominance: the swipe
        // must never contend with vertical scrolling (it read as scroll jank,
        // worst with the keyboard up).
        DragGesture(minimumDistance: 18)
            .onChanged { v in
                guard abs(v.translation.width) > abs(v.translation.height) * 1.6 else { return }
                if v.translation.width > 0 {
                    let drag = min(72, v.translation.width * 0.6)
                    interaction.replyDrag[message.id] = drag
                    if drag >= 40, !interaction.replyArmed {
                        interaction.replyArmed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                } else {
                    interaction.timesReveal = min(Self.timesGutter, -v.translation.width)
                }
            }
            .onEnded { _ in
                if (interaction.replyDrag[message.id] ?? 0) >= 40 { hooks.startReply(message) }
                interaction.replyArmed = false
                withAnimation(.spring(response: 0.35, dampingFraction: 0.72)) {
                    interaction.replyDrag[message.id] = 0
                    interaction.timesReveal = 0
                }
            }
    }

    private func separator(_ sep: TimeSeparator, at seconds: Int64) -> some View {
        Group {
            if sep == .dated {
                Text(chatDayLabel(seconds)).bold() + Text(" \(chatTime(seconds))")
            } else {
                Text(chatTime(seconds))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        // More air above a separator than below — it belongs to the messages
        // that follow it, not the ones before.
        .padding(.top, 18)
        .padding(.bottom, 8)
    }
}

// The web's typing bubble: bouncing dots in the feed, them-side.
struct FeedTypingRow: View {
    let label: String?
    let themeName: String
    let chatFontSize: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            TypingBubble(theme: .named(themeName), label: label)
                // The bubble sizes itself as one MESSAGE line — without the
                // feed's size it fell back to the default and outgrew small
                // text settings.
                .environment(\.chatFontSize, chatFontSize)
            Spacer(minLength: 40)
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 2, trailing: 12))
    }
}
