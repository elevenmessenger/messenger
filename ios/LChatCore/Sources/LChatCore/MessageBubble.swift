import SwiftUI

// The plain-text chat bubble — the first shared SwiftUI leaf view (rendered by
// the Mac debug pane now, destined for the iOS feed too; docs/native-chat.md
// "share the leaf views, specialize the container"). Visual language mirrors
// the web feed (style.css .msg .bubble): 18pt continuous corners with the
// trailing bottom corner tightened to 6pt, 9×13 padding, muted 12pt sender
// name above. Richer message types (reactions, replies, images, files) grow
// alongside this one view at a time.
private extension View {
    // Conditional drag-out wrapper (the provider path names files correctly).
    @ViewBuilder func draggableAttachment(_ item: AttachmentDragItem?) -> some View {
        if let item {
            onDrag { item.makeProvider() }
        } else {
            self
        }
    }
}

/// The side padding of an inline-code chip, as text: a no-break space plus a
/// narrow no-break space (≈0.4em of the proportional system font — the web's
/// 5px on a 0.92em chip is 0.36em). The feed bakes it into the string either
/// side of the code, because a SwiftUI AttributedString background can't pad a
/// run; the composers measure this same string to inset their drawn chip by
/// exactly that width, so a chip looks the same whether you're typing it or
/// reading it back. Both characters are no-break, so a chip never splits
/// across lines.
public let inlineCodeChipPad = "\u{00A0}\u{202F}"

// The feed's reading size, in points — web parity: --msg-font-size in
// style.css (15px desktop default, 17px touch). The Mac injects its Text Size
// pref (View menu ⌘+/⌘−, Settings slider); iOS injects the Dynamic Type body
// size so the system Text Size setting scales the feed. The default is the old
// fixed 16, so a surface that doesn't inject renders exactly as before.
private struct ChatFontSizeKey: EnvironmentKey {
    static let defaultValue: CGFloat = 16
}
public extension EnvironmentValues {
    var chatFontSize: CGFloat {
        get { self[ChatFontSizeKey.self] }
        set { self[ChatFontSizeKey.self] = newValue }
    }
}

// Gather's thread pane can be narrower than the standard media thumbnail.
// The container supplies the space left after its gutter and sender avatar.
private struct ChatMediaMaxWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 260
}
extension EnvironmentValues {
    var chatMediaMaxWidth: CGFloat {
        get { self[ChatMediaMaxWidthKey.self] }
        set { self[ChatMediaMaxWidthKey.self] = newValue }
    }
}

// Set by ReplyThreadView on its rows: inside the thread view every row already
// IS the thread, so a per-row quote card or "N Replies" tally would only point
// back at where the reader is standing — suppress both (the web's
// `.chatapp-thread .reply-quote, .reply-count { display: none }`).
private struct InReplyThreadKey: EnvironmentKey {
    static let defaultValue = false
}
public extension EnvironmentValues {
    var inReplyThread: Bool {
        get { self[InReplyThreadKey.self] }
        set { self[InReplyThreadKey.self] = newValue }
    }
}

// The roster's @mention index (Mentions.swift) — injected by the feed
// containers; nil (surfaces with no roster: Eleven conversations, previews)
// renders text exactly as before. With it, plain runs grow bold mention
// chips, tappable via MentionLink + the container's OpenURLAction.
private struct MentionIndexKey: EnvironmentKey {
    static let defaultValue: MentionIndex? = nil
}
public extension EnvironmentValues {
    var mentionIndex: MentionIndex? {
        get { self[MentionIndexKey.self] }
        set { self[MentionIndexKey.self] = newValue }
    }
}

// The action catalog a bubble offers — one definition feeding both the hover
// strip and the right-click menu (the design doc's "consistent actions").
public struct MessageActions {
    public var canEdit: Bool
    public var onReply: (() -> Void)?
    /// "Reply in thread" (thread-pane spec §3.5): open the message's reply
    /// thread — resolved to its ROOT, so replying to a reply joins the
    /// existing thread — with the caret in the thread's composer, rather
    /// than staging a reply on the channel bar. Same gating as onReply; nil
    /// on surfaces where it's redundant (the docked pane's own bubbles).
    public var onReplyInThread: (() -> Void)?
    /// "Convert to thread": take the inline reply chain hanging under this
    /// message out of the transcript and into a thread rooted on it. Set ONLY
    /// where there is a chain to move (ChatFeedModel.inlineChainIDs) — never on
    /// a message nobody answered, and never inside a thread view, where nothing
    /// inline hangs off a bubble. Confirms before it fires: it reorganises the
    /// chat for everyone and, in v1, can't be undone.
    public var onConvertToThread: (() -> Void)?
    public var onEdit: (() -> Void)?
    public var onDelete: (() -> Void)?
    public var onCopy: (() -> Void)?
    public var onReact: ((String) -> Void)?
    /// Messages' "Show Times": toggles the feed's right-hand time gutter.
    public var timesShown = false
    /// 🤖 The same, read when the menu opens, for a row that isn't rebuilt as
    /// the times toggle (the Mac table's cells).
    public var timesShownLive: (() -> Bool)?
    /// 🤖 The same for canEdit, whose window closes on a clock.
    public var canEditLive: (() -> Bool)?
    public var onToggleTimes: (() -> Void)?
    /// Mute/unmute the sender for me (#578) — wired only on others' messages
    /// that carry a uid (legacy uid-less messages have nothing to key on).
    /// The label needs the resolved display name, so it rides here too.
    public var senderMuted = false
    public var senderLabel = ""
    public var onMutePerson: (() -> Void)?
    /// Report the sender to the space's admins (#578) — same gate as the
    /// mute: others' uid-carrying messages only. Opens the report sheet.
    public var onReport: (() -> Void)?

    public init(canEdit: Bool = false,
                onReply: (() -> Void)? = nil,
                onReplyInThread: (() -> Void)? = nil,
                onEdit: (() -> Void)? = nil,
                onDelete: (() -> Void)? = nil, onCopy: (() -> Void)? = nil,
                onReact: ((String) -> Void)? = nil,
                timesShown: Bool = false, onToggleTimes: (() -> Void)? = nil,
                senderMuted: Bool = false, senderLabel: String = "",
                onMutePerson: (() -> Void)? = nil,
                onReport: (() -> Void)? = nil) {
        self.canEdit = canEdit
        self.onReply = onReply
        self.onReplyInThread = onReplyInThread
        self.onEdit = onEdit
        self.onDelete = onDelete
        self.onCopy = onCopy
        self.onReact = onReact
        self.timesShown = timesShown
        self.onToggleTimes = onToggleTimes
        self.senderMuted = senderMuted
        self.senderLabel = senderLabel
        self.onMutePerson = onMutePerson
        self.onReport = onReport
    }

    /// "Mute Alice" / "Unmute Alice" — one builder so the SwiftUI menu and the
    /// Mac NSMenu can't drift ("them" when no name resolved, like the web).
    public var mutePersonTitle: String {
        let who = senderLabel.isEmpty ? "them" : senderLabel
        return senderMuted ? "Unmute \(who)" : "Mute \(who)"
    }
}

public struct MessageBubble: View {
    public let message: ChatFeedModel.Message
    /// Show the sender name above the bubble (group chats, first of a run).
    public let showSender: Bool
    /// The resolved sender name to show — the model's roster-by-uid lookup
    /// (ChatFeedModel.senderName). Nil falls back to the payload's snapshot.
    public let senderName: String?
    public let senderAvatar: AvatarSource?
    /// Sender photos open on demand; the container owns the enlarged viewer.
    public let onAvatarTap: ((AvatarSource, PlatformImage, CGRect) -> Void)?
    public let theme: ChatTheme
    /// Jump to another message (a quote's parent, or the first reply) — the
    /// container owns scrolling, the leaf just asks.
    public let onJump: ((Int64) -> Void)?
    /// Open the reply-thread view on a root message id. When set, a quote-card
    /// or "N Replies" tap lifts the whole thread (resolved to its ROOT) instead
    /// of jumping the feed; onJump stays the belt for containers without a
    /// thread view (matching the web's scrollToMessage fallback).
    public let onOpenThread: ((Int64) -> Void)?
    /// Resolve an attachment to its encrypted-blob location + key (the feed
    /// model owns the thread key; the leaf just renders what it's given).
    public let blobSource: ((Attachment) -> AvatarSource?)?
    /// A loaded photo was clicked — the container presents the lightbox. The
    /// CGRect is the thumbnail's frame in .global (window) coordinates, so the
    /// lightbox can animate out from the image the way the web's does.
    public let onImageTap: ((Attachment, PlatformImage, CGRect) -> Void)?
    /// A file chip was clicked — the container downloads it (fetch + decrypt
    /// is a deliberate act; the leaf never touches disk).
    public let onFileTap: ((Attachment) -> Void)?
    /// A video card was clicked; the CGRect is the card's window frame so the
    /// video lightbox can zoom out of it like the photo one.
    public let onVideoTap: ((Attachment, CGRect) -> Void)?
    /// The attachment currently downloading, with 0…1 progress — its card
    /// swaps the play badge for a radial ring (the web's showVideoRing).
    public let downloading: (id: String, progress: Double)?
    /// The message actions this bubble offers — the desktop hover strip and
    /// the right-click menu render from the same catalog (reply / react /
    /// copy / edit / delete), so the two entry points can't drift.
    public let actions: MessageActions?
    /// Makes a photo/video card draggable out to the Finder (decrypt-on-drop).
    public let dragItem: ((Attachment) -> AttachmentDragItem?)?
    /// Synchronous unfurl-cache peek: height pre-measurement (the iOS UIKit
    /// feed measures rows before display) must see an already-resolved card.
    public let peekUnfurl: ((URL) -> LinkPreview??)?
    /// A YouTube card was clicked — the container lifts the player into the
    /// lightbox (nil = the card plays in place, like the web).
    public let onYouTube: ((String, Int, CGRect) -> Void)?
    /// Unfurl a URL into a link-preview card (cached by the feed model).
    public let unfurl: ((URL) async -> LinkPreview?)?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatFontSize) private var fontSize
    @Environment(\.inReplyThread) private var inReplyThread
    @Environment(\.mentionIndex) private var mentionIndex

    public init(message: ChatFeedModel.Message, showSender: Bool,
                senderName: String? = nil, senderAvatar: AvatarSource? = nil,
                onAvatarTap: ((AvatarSource, PlatformImage, CGRect) -> Void)? = nil,
                theme: ChatTheme = .classic, onJump: ((Int64) -> Void)? = nil,
                onOpenThread: ((Int64) -> Void)? = nil,
                blobSource: ((Attachment) -> AvatarSource?)? = nil,
                onImageTap: ((Attachment, PlatformImage, CGRect) -> Void)? = nil,
                onFileTap: ((Attachment) -> Void)? = nil,
                onVideoTap: ((Attachment, CGRect) -> Void)? = nil,
                downloading: (id: String, progress: Double)? = nil,
                actions: MessageActions? = nil,
                dragItem: ((Attachment) -> AttachmentDragItem?)? = nil,
                unfurl: ((URL) async -> LinkPreview?)? = nil,
                peekUnfurl: ((URL) -> LinkPreview??)? = nil,
                onYouTube: ((String, Int, CGRect) -> Void)? = nil) {
        self.message = message
        self.showSender = showSender
        self.senderName = senderName
        self.senderAvatar = senderAvatar
        self.onAvatarTap = onAvatarTap
        self.theme = theme
        self.onJump = onJump
        self.onOpenThread = onOpenThread
        self.blobSource = blobSource
        self.onImageTap = onImageTap
        self.onFileTap = onFileTap
        self.onVideoTap = onVideoTap
        self.downloading = downloading
        self.actions = actions
        self.dragItem = dragItem
        self.unfurl = unfurl
        self.peekUnfurl = peekUnfurl
        self.onYouTube = onYouTube
    }


    // The common case — plain text, no chrome around the bubble at all —
    // renders WITHOUT the wrapper VStack and tag scaffolding. The profile
    // pad's hot stacks were almost entirely StackLayout.sizeThatFits
    // recursion (release SwiftUICore, so device Release pays it too), and
    // every stack level costs on every cell recycle; most feed rows are
    // exactly this shape.
    private var isSimpleText: Bool {
        message.attachments.isEmpty
            && message.reply == nil
            && message.reactions.isEmpty
            && !message.edited
            && message.replyCount == 0
            && message.raw.warn != true
            && message.raw.card == nil
            && !(showSender && !message.mine)
            && !message.text.isEmpty
            && Self.cachedFirstLink(message.text) == nil
    }

    public var body: some View {
        if theme.transcript {
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if showSender {
                        SenderAvatar(source: senderAvatar, theme: theme,
                                     name: displaySender, onTap: onAvatarTap)
                    } else {
                        Color.clear.frame(width: 32, height: 0)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    if showSender {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(displaySender)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(ink)
                            Text(chatTime(message.at))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    bubbleBody
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            bubbleBody
        }
    }

    private struct SenderAvatar: View {
        let source: AvatarSource?
        let theme: ChatTheme
        let name: String
        let onTap: ((AvatarSource, PlatformImage, CGRect) -> Void)?
        @Environment(\.colorScheme) private var scheme
        @State private var loadedAvatar: (source: AvatarSource, image: PlatformImage)?
        @State private var liveFrame = LiveFrame()

        private var image: PlatformImage? {
            guard let loadedAvatar, loadedAvatar.source == source else { return nil }
            return loadedAvatar.image
        }

        var body: some View {
            Group {
                if let onTap, let source, let image {
                    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                    avatar.overlay {
                        AvatarClickTarget(label: "View \(name)’s photo") { frame in
                            onTap(source, image, frame)
                        }
                    }
                    #else
                    Button { onTap(source, image, liveFrame.rect) } label: { avatar }
                        .buttonStyle(.plain)
                        .accessibilityLabel("View \(name)’s photo")
                        .trackingFrame(into: liveFrame)
                    #endif
                } else {
                    avatar.accessibilityHidden(true)
                }
            }
            .frame(width: 32, height: 32)
            .task(id: source) {
                loadedAvatar = nil
                guard let source else { return }
                if let cached = BlobImageLoader.shared.cached(source.blobID, maxPixel: avatarImageMaxPixel) {
                    loadedAvatar = (source, cached)
                    return
                }
                let loaded = await BlobImageLoader.shared.image(source, maxPixel: avatarImageMaxPixel)
                guard !Task.isCancelled, let loaded else { return }
                loadedAvatar = (source, loaded)
            }
        }

        private var avatar: some View {
            ZStack {
                if let image {
                    Image(platform: image).resizable().scaledToFill()
                } else {
                    Circle().fill(theme.bubbleThem.resolved(scheme))
                    Image(systemName: "person.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.accent.resolved(scheme))
                }
            }
            .frame(width: 32, height: 32)
            .clipShape(Circle())
            .contentShape(Circle())
        }
    }

    private var displaySender: String {
        let name = senderName ?? message.name
        return name.isEmpty ? (message.mine ? "You" : "Member") : name
    }

    @ViewBuilder private var bubbleBody: some View {
        if isSimpleText {
            bubble
                .modifier(ActionsChrome(owner: self))
        } else {
            fullBody
                .modifier(ActionsChrome(owner: self))
        }
    }

    private var fullBody: some View {
        VStack(alignment: message.mine && !theme.transcript ? .trailing : .leading, spacing: 3) {
            if !theme.transcript, showSender, !message.mine, !(senderName ?? message.name).isEmpty {
                Text(senderName ?? message.name)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            // An admin warning (#578) keeps the ordinary bubble but announces
            // itself — a formal notice should never read like small talk
            // (web: .warn-tag in buildMessageEl). Spoken as part of the bubble
            // (the tag itself is hidden from VoiceOver; the bubble's label
            // carries the notice) so the framing survives accessibility too.
            if message.raw.warn == true {
                Text("⚠️ A notice from an admin")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.red) // the native danger tone (web --danger)
                    .padding(.horizontal, 6)
                    .accessibilityHidden(true)
            }
            if !inReplyThread, let reply = message.reply, reply.name != nil || reply.snippet != nil {
                replyQuote(reply)
            }
            ForEach(message.attachments, id: \.id) { att in
                if att.isImage {
                    AttachmentImage(attachment: att, source: blobSource?(att), theme: theme,
                                    onTap: onImageTap)
                        .draggableAttachment(dragItem?(att))
                } else if att.isVideo {
                    VideoCard(attachment: att, mine: message.mine, theme: theme,
                              posterSource: att.poster.flatMap {
                                  blobSource?(Attachment(id: $0, type: "image/jpeg"))
                              },
                              ringProgress: downloading?.id == att.id ? downloading?.progress : nil,
                              onTap: onVideoTap)
                        .draggableAttachment(dragItem?(att))
                } else {
                    FileChip(attachment: att, mine: message.mine, theme: theme,
                             ringProgress: downloading?.id == att.id ? downloading?.progress : nil,
                             onTap: onFileTap)
                }
            }
            // Web parity (chat.js): a message with a VALID card renders the
            // card as its body — the text is that card's plain fallback and
            // would be duplication beside it. An invalid/unknown card fails
            // closed (Card.normalize → nil) and the text bubble shows instead.
            if let card = Card.normalize(message.raw.card) {
                CardView(card: card)
            } else {
                if !message.text.isEmpty {
                    if message.raw.warn == true {
                        // The warn tag above is a11y-hidden; the bubble speaks
                        // the notice so the framing is never lost to VoiceOver.
                        bubble.accessibilityLabel("A notice from an admin. \(message.text)")
                    } else {
                        bubble
                    }
                }
                // The web's precedence (chat.js): a YouTube link gets the
                // click-to-play card; any other link gets the unfurl preview.
                if let link = Self.cachedFirstLink(message.text) {
                    if let yt = youtubeId(link) {
                        YouTubeCard(id: yt.id, start: yt.start, onPlay: onYouTube)
                    } else if let unfurl {
                        LinkPreviewCard(link: link, theme: theme, unfurl: unfurl,
                                        cached: peekUnfurl?(link) ?? nil)
                    }
                }
            }
            if !message.reactions.isEmpty {
                reactionChips
            }
            if message.edited {
                Text("edited")
                    .font(.system(size: 11)) // .edited-tag
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
            if !inReplyThread, message.replyCount > 0 {
                repliesTag
            }
        }
        // ActionsChrome provides the native right-click menu on Mac;
        // touch surfaces keep their context menu. Gather rows own hover shortcuts.
    }

    // The action chrome, attached ONLY when this surface offers actions:
    // the iOS feed passes nil (its UIKit list owns the long-press menu),
    // and installing the interaction anyway cost ~1ms on every cell
    // recycle — pure scroll-path waste for a menu that could never show.
    // The thread view and any other actions-bearing surface keep it. On
    // the Mac it's the MessageRightClick overlay; on touch, the context
    // menu whose preview shape hugs the bubble — without that shape UIKit
    // snapshots the whole row stack (bubble + reactions + preview card)
    // and flashes a rectangular background while the menu opens.
    private struct ActionsChrome: ViewModifier {
        let owner: MessageBubble
        func body(content: Content) -> some View {
            if let actions = owner.actions, !owner.message.action {
                #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                content.overlay {
                    MessageRightClick(id: owner.message.id, actions: actions,
                                      mine: owner.message.mine,
                                      timestamp: owner.hoverTime)
                }
                #else
                content
                    .contentShape(.contextMenuPreview,
                                  RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contextMenu { owner.menuItems(actions) }
                #endif
            } else {
                content
            }
        }
    }

    // The Messages-inspired context menu: the reaction row up top (a palette
    // ControlGroup renders the six-emoji allowlist as a Tapback-style row),
    // then Reply / Copy / Edit / Delete, and the timestamp as a quiet footer.
    @ViewBuilder private func menuItems(_ actions: MessageActions) -> some View {
        if actions.onReact != nil {
            ControlGroup {
                ForEach(ChatFeedModel.allowedReactions, id: \.self) { emoji in
                    Button { actions.onReact?(emoji) } label: {
                        // Palette rows render IMAGE labels only — a text-emoji
                        // button comes out invisible, so rasterise the glyph.
                        Image(platform: Self.emojiImage(emoji))
                    }
                }
            }
            .controlGroupStyle(.palette)
        }
        if let reply = actions.onReply {
            Button("Reply…", action: reply)
        }
        // Right after Reply, as on the web — the label alone tells them apart.
        if let inThread = actions.onReplyInThread {
            Button("Reply in Thread…", action: inThread)
        }
        // Right after the thread verb: the two are about the same place, one
        // for what comes next and one for what already happened. Present only
        // when there's a chain under this message to move.
        if let convert = actions.onConvertToThread {
            Button("Convert to Thread…", action: convert)
        }
        if let copy = actions.onCopy {
            Button("Copy", action: copy)
        }
        if actions.canEditLive?() ?? actions.canEdit, let edit = actions.onEdit {
            Button("Edit…", action: edit)
        }
        if let mute = actions.onMutePerson {
            Button(actions.mutePersonTitle, action: mute)
        }
        if let report = actions.onReport {
            Button("Report", action: report) // matches the web's plain label
        }
        if message.mine, let delete = actions.onDelete {
            Divider() // the native idiom for a destructive action set apart
            Button("Delete…", role: .destructive, action: delete)
        }
    }

    // Rasterise an emoji for the palette row (image labels only), cached.
    // Internal, not private: the Mac's NSMenu builds the same palette row out
    // of real menu items (MessageRightClick) and needs the same glyphs.
    private static var emojiImages: [String: PlatformImage] = [:]
    static func emojiImage(_ emoji: String) -> PlatformImage {
        if let hit = emojiImages[emoji] { return hit }
        let side = 36.0 // @2x for a crisp ~18pt menu glyph
        let attrs: [NSAttributedString.Key: Any] = [.font: PlatformFont.systemFont(ofSize: 28)]
        let string = NSAttributedString(string: emoji, attributes: attrs)
        // AppKit and UIKit disagree on boundingRect's signature (UIKit
        // requires the context parameter).
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let bounds = string.boundingRect(with: CGSize(width: side, height: side), options: [])
        let image = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            string.draw(at: CGPoint(x: (rect.width - bounds.width) / 2,
                                    y: (rect.height - bounds.height) / 2))
            return true
        }
        #else
        let bounds = string.boundingRect(with: CGSize(width: side, height: side),
                                         options: [], context: nil)
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            string.draw(at: CGPoint(x: (side - bounds.width) / 2, y: (side - bounds.height) / 2))
        }
        #endif
        emojiImages[emoji] = image
        return image
    }

    // The tappable quote of the parent, above the bubble (à la Messages) —
    // style.css .reply-quote: bordered, 14pt corners, muted name + one-line
    // ellipsized snippet; tapping jumps to the quoted message.
    //
    // Two verbs, two cards. A THREAD reply is only ever rendered inline
    // because its root is paged out, so its card is the way back into its
    // thread: when that thread holds more than this one reply the card wears
    // the same link-coloured "N Replies" the root wears (web:
    // .reply-quote-thread) — inside the card, so the whole thing reads as one
    // way in rather than a quote with a badge stuck on.
    private func replyQuote(_ reply: ReplyRef) -> some View {
        let threadLink = ChatFeedModel.threadLinkCount(message)
        return Button {
            // A THREAD reply's card opens its thread on the root it points at.
            // A PLAIN reply's card is a quote, and tapping a quote jumps to the
            // message it quotes — the behaviour that predates threads, and the
            // one a reader expects when nothing here said "thread". The jump is
            // also the belt for a container with no thread view.
            if let root = ChatFeedModel.threadRootID(of: message), let open = onOpenThread {
                open(root)
            } else if let id = reply.id, id > 0 {
                onJump?(id)
            }
        } label: {
            if theme.transcript {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if let name = reply.name, !name.isEmpty {
                        Text(name)
                            .fontWeight(.bold)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    Text(reply.snippet ?? "")
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if threadLink > 0 {
                        Text(ChatFeedModel.replyCountLabel(threadLink))
                            .foregroundStyle(theme.accent.resolved(scheme))
                            .fixedSize()
                    }
                }
                .font(.system(size: max(11, fontSize - 3)))
                .foregroundStyle(.secondary)
                .padding(.leading, 9)
                .padding(.vertical, 3)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(theme.accent.resolved(scheme).opacity(0.4))
                        .frame(width: 2)
                }
                .contentShape(Rectangle())
            } else {
                VStack(alignment: message.mine && !theme.transcript ? .trailing : .leading, spacing: 1) {
                    if let name = reply.name, !name.isEmpty {
                        Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Text(reply.snippet ?? "")
                        // two notches under the reading size at every size, like
                        // the web's .reply-quote-text (calc(var(--msg-font-size) - 2px))
                        .font(.system(size: fontSize - 2))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: message.mine && !theme.transcript ? .trailing : .leading)
                    if threadLink > 0 {
                        Text(ChatFeedModel.replyCountLabel(threadLink))
                            .font(.system(size: 11, weight: .semibold)) // the tally's own type
                            .foregroundStyle(theme.accent.resolved(scheme))
                            .monospacedDigit()
                            .padding(.top, 1)
                    }
                }
                .padding(EdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        // The card's own name says what tapping it does — "4 Replies" alone is
        // a number read aloud. It keeps the visible label inside the spoken one
        // (WCAG 2.5.3) and carries the quote it replaced.
        .modifier(QuoteLabel(text: threadLink > 0
            ? quoteThreadAccessibilityLabel(reply, count: threadLink) : nil))
    }

    // Applied only when there's something to say: an unconditional
    // .accessibilityLabel would replace the plain card's default reading
    // (its name + snippet) with whatever we handed it.
    private struct QuoteLabel: ViewModifier {
        let text: String?
        func body(content: Content) -> some View {
            if let text {
                content.accessibilityLabel(Text(text))
            } else {
                content
            }
        }
    }

    // "Open thread, 4 Replies — quoting Al: see you at six".
    private func quoteThreadAccessibilityLabel(_ reply: ReplyRef, count: Int) -> String {
        let opener = "Open thread, \(ChatFeedModel.replyCountLabel(count))"
        let quoted = [reply.name, reply.snippet].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
        return quoted.isEmpty ? opener : "\(opener) — quoting \(quoted)"
    }

    // "N Replies" under a message that's been replied to — jumps to the first
    // reply (style.css .reply-count, link-coloured).
    private var repliesTag: some View {
        Button {
            // The tally only renders under a loaded root — this message IS the
            // thread's root, so open the view on it (web buildReplyCount);
            // jump-to-first-reply stays the no-thread-view belt.
            if let open = onOpenThread {
                open(message.id)
            } else if let id = message.firstReplyID {
                onJump?(id)
            }
        } label: {
            Text(ChatFeedModel.replyCountLabel(message.replyCount))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.accent.resolved(scheme))
                .padding(.horizontal, theme.transcript ? 0 : 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // The per-emoji tallies under the bubble, tucked toward its tail — the
    // count sits beside the emoji once it passes 1, and your own reaction is
    // unmistakable: accent-tinted fill plus the accent ring.
    private var reactionChips: some View {
        HStack(spacing: 4) {
            ForEach(message.reactions, id: \.emoji) { r in
                reactionChip(r)
            }
        }
        // iMessage seating: the cluster PERCHES on the bubble's tail corner,
        // overlapping its bottom edge rather than hanging below it. The negative
        // top padding lifts the row into the bubble (~8pt, landing inside its
        // 9pt bottom padding so it kisses the corner without covering text) and
        // reclaims the space so following tags tuck up under it; the VStack's
        // trailing/leading alignment already hugs the tail. The grey pill (a
        // shade darker than the bubble) carries its own contrast, so it seats
        // cleanly over the corner without a cutout halo.
        .padding(.top, theme.transcript ? 5 : -11) // -(≈8 overlap + the VStack's 3pt row spacing)
        .offset(x: theme.transcript ? 0 : (message.mine ? 2 : -2)) // lean the cluster off the corner
        .padding(.horizontal, 2)
    }

    // One reaction pill: a flat grey Tapback, a shade darker than the them-bubble
    // so it holds up against the feed and any bubble it overlaps. Everyone else's
    // is just grey and borderless; YOUR own is the only one that gets the accent
    // ring — flush to the pill edge, no backdrop halo. The count appears only once
    // a second person piles on (a lone "1" is noise — matches the web).
    @ViewBuilder private func reactionChip(_ r: Reaction) -> some View {
        let ink = theme.bubbleThemInk.resolved(scheme)
        HStack(spacing: 3) {
            Text(r.emoji).font(.system(size: 13))
            if r.count > 1 {
                Text("\(r.count)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.7))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            // Shape-only fill/ring/shadow (kept off the glyphs).
            ZStack {
                Capsule().fill(theme.bubbleThem.resolved(scheme))
                Capsule().fill(ink.opacity(0.08)) // nudge a shade darker than the bubble
            }
            // Yours only — the accent ring sits flush at the pill edge (no halo).
            .overlay {
                if r.isMine { Capsule().strokeBorder(theme.accent.resolved(scheme), lineWidth: 1) }
            }
            .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.06), radius: 1, y: 0.5)
        }
    }

    @ViewBuilder private var bubble: some View {
        // A message of just a few emoji renders large and bubble-less
        // (style.css .jumbo-emoji), like the web.
        if emojiOnlyCount(message.text) > 0 {
            Text(message.text)
                .font(.system(size: 44))
                .padding(.vertical, 2)
                .help(hoverTime)
        } else {
            // The allowlisted CommonMark subset (#531): MarkdownTree.swift is
            // the twin of web/static/markdown.js, so a bubble's block/inline
            // structure is identical in both feeds (vector-pinned).
            MDBlockListView(
                blocks: Self.cachedTree(message.text),
                ctx: MDContext(fontSize: fontSize, ink: ink, mine: message.mine,
                               mentions: mentionIndex, lineSpacing: theme.messageLineSpacing))
            #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            // Selectable AND right-clickable: the MessageRightClick catcher
            // above only claims right/ctrl-clicks, so left-drag selection
            // reaches the text system while our menu owns the context click.
            // Mac-only: on touch the long-press menu owns Copy (native
            // selection/callout is suppressed on bubbles, like the web), and
            // the selection machinery cost real time on every cell recycle.
            .textSelection(.enabled)
            #endif
            .padding(theme.transcript ? EdgeInsets() : EdgeInsets(top: 9, leading: 13, bottom: 9, trailing: 13))
            .foregroundStyle(ink)
            .background(shape.fill(theme.transcript ? Color.clear : message.mine
                ? theme.bubbleMe.resolved(scheme)
                : theme.bubbleThem.resolved(scheme)))
            // Mac-assed timestamp: hover for the exact time instead of
            // cluttering every row (the web shows time on demand too).
            .help(hoverTime)
        }
    }

    // Everything a nested markdown block needs from its bubble. Kept tiny so
    // the recursive views below stay value types with cheap bodies.
    struct MDContext {
        let fontSize: CGFloat
        let ink: Color
        let mine: Bool
        let mentions: MentionIndex?
        var lineSpacing: CGFloat = 2
    }

    // Blocks stack exactly as web's .bubble children do (6pt gaps). The two
    // structs recurse into each other for quotes and list items.
    struct MDBlockListView: View {
        let blocks: [MDBlock]
        let ctx: MDContext
        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(blocks.indices, id: \.self) { i in
                    MDBlockView(block: blocks[i], ctx: ctx)
                }
            }
        }
    }

    struct MDBlockView: View {
        let block: MDBlock
        let ctx: MDContext
        var body: some View {
            switch block {
            case .p(let children):
                // A single unstyled run — most messages — skips the
                // AttributedString build/replay entirely: plain Text lays
                // out measurably cheaper, and this runs per cell recycle.
                // A possible @mention (any "@" while a roster is injected)
                // must take the rich path to grow its chip.
                if children.count == 1, case .text(let s) = children[0],
                   !(ctx.mentions?.mayMention(s) ?? false) {
                    Text(s)
                        .font(.system(size: ctx.fontSize))
                        .lineSpacing(ctx.lineSpacing)
                } else {
                    Text(MessageBubble.inlineText(children, ctx: ctx))
                        // The reading size comes from \.chatFontSize (web
                        // parity: style.css --msg-font-size) — the Mac's pref
                        // or iOS's Dynamic Type body size; derived sizes keep
                        // the fixed ratios they've always had against it.
                        .font(.system(size: ctx.fontSize))
                        .lineSpacing(ctx.lineSpacing)
                        .tint(ctx.ink) // links inherit the bubble's ink, underlined
                }
            case .codeBlock(let text, _):
                // ``` fence — verbatim monospace on the chip background, long
                // lines scrolling rather than wrapping (.msg .bubble pre).
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(text)
                        .font(.system(size: ctx.fontSize * (13.5 / 16), design: .monospaced))
                }
                .padding(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(ctx.ink.opacity(ctx.mine ? 0.22 : 0.08)))
            case .quote(let children):
                // "> " blockquote — quiet left rule, slightly dimmed content;
                // quotes now hold whole blocks (lists, fences, nested quotes).
                MDBlockListView(blocks: children, ctx: ctx)
                    .opacity(0.75)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(ctx.ink.opacity(0.35))
                            .frame(width: 3)
                    }
            case .ul(let items):
                MDListView(marker: { _ in "•" }, items: items, ctx: ctx)
            case .ol(let start, let items):
                MDListView(marker: { i in "\(start + i)." }, items: items, ctx: ctx)
            }
        }
    }

    // Tight lists, like the web: marker column + the item's blocks. Ordered
    // markers render with monospaced digits so multi-digit lists align.
    struct MDListView: View {
        let marker: (Int) -> String
        let items: [[MDBlock]]
        let ctx: MDContext
        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(items.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(marker(i))
                            .font(.system(size: ctx.fontSize))
                            .monospacedDigit()
                            .foregroundStyle(ctx.ink.opacity(0.75))
                        MDBlockListView(blocks: items[i], ctx: ctx)
                    }
                }
            }
            .padding(.leading, 4)
        }
    }

    private var ink: Color {
        message.mine ? theme.bubbleMeInk.resolved(scheme) : theme.bubbleThemInk.resolved(scheme)
    }

    private var hoverTime: String {
        if let hit = Self.hoverTimeMemo[message.at] { return hit }
        if Self.hoverTimeMemo.count > 600 { Self.hoverTimeMemo.removeAll() }
        let built = Date(timeIntervalSince1970: TimeInterval(message.at))
            .formatted(date: .abbreviated, time: .shortened)
        Self.hoverTimeMemo[message.at] = built
        return built
    }
    // .formatted goes through ICU — cheap once, real money when every visible
    // bubble re-evaluates its body on each model publish.
    @MainActor private static var hoverTimeMemo: [Int64: String] = [:]

    // Inline runs with the web's formatting applied — MarkdownTree.swift is
    // the twin of web/static/markdown.js, so **bold**, _italics_, `code`,
    // ~strikes~ and links render the same in both feeds, and marks now nest.
    // Parse + build results memoised: SwiftUI re-evaluates every visible
    // bubble's body on any model publish AND builds fresh rows as they
    // materialise mid-scroll — re-parsing (cmark now, heavier than the old
    // regex pass) + rebuilding the AttributedString each time was a per-frame
    // cost that read as periodic scroll hitching.
    private struct InlineKey: Hashable {
        let size: CGFloat
        let mine: Bool
        // 🤖 Links, code chips and mentions bake the bubble's ink into the
        // runs, so it keys the memo too — theme AND appearance. Without it, a
        // link built once for light mode replayed near-black on dark bubbles.
        let ink: Color
        // Mention chips bake the viewer's roster into the runs, so the
        // index's rev keys the memo — a rename or late label decrypt must
        // rebuild, not replay (the web's repaintMentionsOf, done here).
        let mentionRev: Int
        let children: [MDInline]
    }
    // Two-generation memos (Memo.swift) — the old `removeAll()`-at-600 caps
    // wiped every cache whenever one filled, so a long session re-parsed
    // whole feeds on thread open (the 1–3s opens of #1210).
    @MainActor private static var richMemo = Memo<InlineKey, AttributedString>()
    @MainActor private static var treeMemo = Memo<String, [MDBlock]>()

    @MainActor static func cachedTree(_ text: String) -> [MDBlock] {
        treeMemo.get(text) { markdownTree(text) }
    }

    // firstLink re-runs the block + URL regex scan from scratch — memoised for
    // the same reason as the parses above: it's called from every non-card
    // bubble's body, on every publish and every row materialisation.
    @MainActor private static var linkMemo = Memo<String, URL?>()

    @MainActor static func cachedFirstLink(_ text: String) -> URL? {
        linkMemo.get(text) { firstLink(text) }
    }

    @MainActor static func inlineText(_ children: [MDInline], ctx: MDContext) -> AttributedString {
        // The built runs bake in \.chatFontSize, so it's part of the key — a
        // ⌘+ / Text Size change must rebuild, not replay the old size.
        let key = InlineKey(size: ctx.fontSize, mine: ctx.mine, ink: ctx.ink,
                            mentionRev: ctx.mentions?.rev ?? 0, children: children)
        return richMemo.get(key) { buildInline(children, ctx: ctx) }
    }

    // Recursive, so nesting composes the way the web's element tree does:
    // bold inside italic, marks inside link labels, strike over either.
    private static func buildInline(
        _ children: [MDInline], ctx: MDContext,
        bold: Bool = false, italic: Bool = false, strike: Bool = false
    ) -> AttributedString {
        func styled(_ s: String) -> AttributedString {
            var a = AttributedString(s)
            if bold || italic {
                var f: Font = .system(size: ctx.fontSize, weight: bold ? .bold : .regular)
                if italic { f = f.italic() }
                a.font = f
            } // plain runs carry no font, inheriting the paragraph Text's
            if strike { a.strikethroughStyle = .single }
            return a
        }
        // An @mention chip: the web's .mention — semibold, bubble ink, no
        // underline. Tappable ones carry the MentionLink URL for the feed's
        // OpenURLAction; a self-mention stays plain bold (web mentionable()).
        func mentionRun(_ e: MentionIndex.Entry) -> AttributedString {
            var a = AttributedString("@" + e.display)
            var f: Font = .system(size: ctx.fontSize, weight: bold ? .bold : .semibold)
            if italic { f = f.italic() }
            a.font = f
            if strike { a.strikethroughStyle = .single }
            if e.tappable, let url = MentionLink.url(uid: e.uid) {
                a.link = url
                a.foregroundColor = ctx.ink // never the tint blue links get
            }
            return a
        }
        var out = AttributedString()
        for node in children {
            switch node {
            case .text(let s):
                // Mentions are scanned only in plain runs — never inside
                // code or link labels — matching the web's plain hook.
                if let idx = ctx.mentions, idx.mayMention(s) {
                    for seg in idx.split(s) {
                        switch seg {
                        case .text(let t): out += styled(t)
                        case .mention(let e): out += mentionRun(e)
                        }
                    }
                } else {
                    out += styled(s)
                }
            case .br:
                out += AttributedString("\n")
            case .code(let s):
                // The side padding is baked into the string — an AttributedString
                // background can't pad a run (web: 1px 5px). The pad renders in the
                // PROPORTIONAL system font on purpose: a monospaced font gives every
                // space a full cell (~0.6em), which is why the feed's chip used to sit
                // so much roomier than the composer's. See inlineCodeChipPad.
                let codeSize = ctx.fontSize * 0.92 // 0.92em (style.css)
                let fill = ctx.ink.opacity(ctx.mine ? 0.22 : 0.08)
                func chipRun(_ text: String, mono: Bool) -> AttributedString {
                    var r = AttributedString(text)
                    r.font = mono ? .system(size: codeSize, design: .monospaced)
                                  : .system(size: codeSize)
                    r.backgroundColor = fill
                    if strike { r.strikethroughStyle = .single }
                    return r
                }
                let pad = chipRun(inlineCodeChipPad, mono: false)
                out += pad + chipRun(s, mono: true) + pad
            case .link(let href, let linkChildren):
                // No mention scan inside a link's label (web parity: the
                // plain hook never runs inside <a>) — and a chip's own link
                // must never fight the label's real href.
                let linkCtx = MDContext(fontSize: ctx.fontSize, ink: ctx.ink,
                                        mine: ctx.mine, mentions: nil)
                var a = buildInline(linkChildren, ctx: linkCtx, bold: bold, italic: italic, strike: strike)
                if let url = URL(string: href) { a.link = url }
                a.underlineStyle = .single
                a.foregroundColor = ctx.ink
                out += a
            case .strong(let inner):
                out += buildInline(inner, ctx: ctx, bold: true, italic: italic, strike: strike)
            case .em(let inner):
                out += buildInline(inner, ctx: ctx, bold: bold, italic: true, strike: strike)
            case .strike(let inner):
                out += buildInline(inner, ctx: ctx, bold: bold, italic: italic, strike: true)
            }
        }
        return out
    }

    // The unfurled OpenGraph card under a bubble with a link — style.css
    // .lp-card: 280 max, image capped at 150 and cover-cropped, title/desc/host
    // on the them-bubble background. Clicking opens the link in the browser.
    private struct LinkPreviewCard: View {
        let link: URL
        let theme: ChatTheme
        let unfurl: (URL) async -> LinkPreview?

        @Environment(\.colorScheme) private var scheme
        @Environment(\.openURL) private var openURL
        @State private var preview: LinkPreview?

        init(link: URL, theme: ChatTheme, unfurl: @escaping (URL) async -> LinkPreview?,
             cached: LinkPreview?? = nil) {
            self.link = link
            self.theme = theme
            self.unfurl = unfurl
            // A resolved cache entry renders SYNCHRONOUSLY — off-screen height
            // measurement never runs .task, so without this the card would be
            // invisible to the measuring pass.
            _preview = State(initialValue: cached ?? nil)
        }

        var body: some View {
            // The task must hang off a view that EXISTS pre-fetch — lifecycle
            // modifiers never fire on an empty view, so a bare `if let` here
            // silently never unfurled anything. The 1×1 clear placeholder is
            // the fetch's anchor.
            Group {
                if let preview {
                    card(preview)
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }
            // Identity-reused on recycle (see AttachmentImage): another
            // link's resolved card must not render under this URL while the
            // fresh unfurl runs.
            .onChange(of: link) { _, _ in preview = nil }
            // A cancelled task (the row went away, or recycled onto another
            // link) must never write its answer back: the model keeps the
            // fetch alive past the cancellation, so the row that replaces this
            // one gets the card — clobbering `preview` here would blank it.
            .task(id: link) {
                let resolved = await unfurl(link)
                guard !Task.isCancelled else { return }
                preview = resolved
            }
        }

        private func card(_ preview: LinkPreview) -> some View {
            Button {
                openURL(preview.url)
            } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            if let imageURL = preview.imageURL {
                                AsyncImage(url: imageURL) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Color.clear
                                }
                                // A FIXED slot, not max-caps: the card's
                                // height must be identical before and after
                                // the image loads — the measure pass never
                                // loads images, and a load-dependent height
                                // is a cell whose card paints over the rows
                                // below it (the 2026-07-21 App-test-group
                                // separator overlap: cell 227 vs ideal 366,
                                // the delta exactly this slot).
                                .frame(width: 280, height: 150)
                                .clipped()
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preview.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(2)
                                if !preview.description.isEmpty {
                                    Text(preview.description)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Text(preview.url.host() ?? "")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 3)
                            }
                            .padding(EdgeInsets(top: 8, leading: 11, bottom: 8, trailing: 11))
                        }
                        .frame(maxWidth: 280, alignment: .leading)
                        .background(theme.bubbleThem.resolved(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.quaternary, lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    // A download chip for a non-image, non-video attachment — style.css
    // .file-chip: emoji icon, name + size, bubble colours (me-tinted on own
    // messages). Tapping downloads (fetch + decrypt happens in the container);
    // while that runs the icon becomes a progress ring, mirroring the video
    // card's showVideoRing.
    private struct FileChip: View {
        let attachment: Attachment
        let mine: Bool
        let theme: ChatTheme
        let ringProgress: Double?   // non-nil while this file downloads
        let onTap: ((Attachment) -> Void)?

        @Environment(\.colorScheme) private var scheme

        var body: some View {
            Button { onTap?(attachment) } label: {
                HStack(spacing: 6) {
                    if let ringProgress {
                        ZStack {
                            Circle().stroke(.primary.opacity(0.2), lineWidth: 2)
                            Circle().trim(from: 0, to: max(0.05, ringProgress))
                                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 22, height: 22)
                    } else {
                        Text(fileIcon(attachment.name)).font(.system(size: 22))
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(attachment.name ?? "file")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let size = attachment.size {
                            Text(formatBytes(size))
                                .font(.system(size: 12))
                                .opacity(0.7)
                        }
                    }
                }
                .padding(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(mine ? theme.bubbleMeInk.resolved(scheme)
                                      : theme.bubbleThemInk.resolved(scheme))
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(mine ? theme.bubbleMe.resolved(scheme)
                               : theme.bubbleThem.resolved(scheme)))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(attachment.name ?? "file")
        }
    }

    // A video attachment: the poster frame (sized like an image) with a play
    // badge and duration chip — chat.js buildVideoCard's resting state. Tapping
    // hands the attachment to the container (download for now; in-place
    // playback without writing plaintext to disk is a follow-up).
    private struct VideoCard: View {
        let attachment: Attachment
        let mine: Bool
        let theme: ChatTheme
        let posterSource: AvatarSource?
        let ringProgress: Double?   // non-nil while this clip downloads
        let onTap: ((Attachment, CGRect) -> Void)?

        @Environment(\.chatMediaMaxWidth) private var mediaMaxWidth
        @Environment(\.colorScheme) private var scheme
        @State private var poster: PlatformImage?
        // The card's live window frame — the video lightbox zooms out from here.
        // A non-observed holder, not @State: reactively storing it looped layout
        // (see LiveFrame / #580). Read at tap time only.
        @State private var liveFrame = LiveFrame()

        var body: some View {
            let box = displaySize()
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(theme.bubbleThem.resolved(scheme))
                if let poster {
                    Image(platform: poster)
                        .resizable()
                        .scaledToFill()
                        .frame(width: box.width, height: box.height)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                // While the clip downloads, a radial progress ring wraps the
                // play badge (the web's showVideoRing).
                Image(systemName: "play.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.white)
                    .padding(14)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .overlay {
                        if let p = ringProgress {
                            // Flush with the badge's black disc: the stroke is
                            // centred on its path, so inset by half the line
                            // width and the ring's outer edge kisses the rim.
                            ZStack {
                                Circle().stroke(.white.opacity(0.3), lineWidth: 3)
                                Circle()
                                    .trim(from: 0, to: p)
                                    .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: p)
                            }
                            .padding(1.5)
                        }
                    }
                if let dur = attachment.dur {
                    Text(formatDuration(dur))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.black.opacity(0.55)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: .bottomTrailing)
                        .padding(8)
                }
            }
            .frame(width: box.width, height: box.height)
            .trackingFrame(into: liveFrame)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onTapGesture { onTap?(attachment, liveFrame.rect) }
            // Identity-reused on recycle (see AttachmentImage): the previous
            // clip's poster must not survive into another message's card.
            .onChange(of: attachment.id) { _, _ in poster = nil }
            .task(id: attachment.id) {
                guard poster == nil, let posterSource else { return }
                poster = await BlobImageLoader.shared.image(posterSource,
                                                            maxPixel: feedImageMaxPixel)
            }
            .help(attachment.name ?? "video")
        }

        private func displaySize() -> CGSize {
            guard let w = attachment.w, let h = attachment.h, w > 0, h > 0 else {
                return CGSize(width: mediaMaxWidth, height: mediaMaxWidth * 160 / 260)
            }
            let scale = min(Double(mediaMaxWidth) / Double(w), 320.0 / Double(h), 1)
            return CGSize(width: Double(w) * scale, height: Double(h) * scale)
        }
    }

    // One image attachment, sized exactly like the web (.msg-image + chat.js):
    // the payload's w/h reserve the final box BEFORE the blob decrypts, so the
    // feed doesn't jump as photos pop in; capped at 260×320, 18pt corners,
    // them-bubble placeholder while loading.
    private struct AttachmentImage: View {
        let attachment: Attachment
        let source: AvatarSource?
        let theme: ChatTheme
        let onTap: ((Attachment, PlatformImage, CGRect) -> Void)?

        @Environment(\.chatMediaMaxWidth) private var mediaMaxWidth
        @Environment(\.colorScheme) private var scheme
        @State private var image: PlatformImage?
        @State private var blur: PlatformImage?

        // 🤖 A photo already decoded is there on the row's first frame: `.task`
        // runs a beat later, so a row built fresh (scrolling back through the
        // Mac table) would otherwise flash its placeholder.
        init(attachment: Attachment, source: AvatarSource?, theme: ChatTheme,
             onTap: ((Attachment, PlatformImage, CGRect) -> Void)?) {
            self.attachment = attachment
            self.source = source
            self.theme = theme
            self.onTap = onTap
            if let source, let hit = BlobImageLoader.shared.cached(source.blobID, maxPixel: Self.decodeSize(attachment)) {
                _image = State(initialValue: hit)
            }
        }

        // What the feed decodes to: downsampled to its box class, except a Mac
        // animated GIF, which keeps the full multi-frame NSImage so it plays.
        private static func decodeSize(_ attachment: Attachment) -> Int? {
            #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            attachment.isGIF ? nil : feedImageMaxPixel
            #else
            feedImageMaxPixel
            #endif
        }

        // The thumbnail's live window frame — the lightbox zooms out from here.
        // A non-observed holder, not @State: reactively storing it looped layout
        // (see LiveFrame / #580). Read at tap time only.
        @State private var liveFrame = LiveFrame()
        // Animated GIFs only: reduced-motion users get them paused at first.
        @State private var playing = !gifsStartPaused()

        var body: some View {
            let box = displaySize()
            ZStack {
                // Under everything: the BlurHash ghost of the photo when the
                // payload carries one (native sends do; web sends fall back to
                // the flat bubble fill until the web adopts bh).
                if let blur {
                    Image(platform: blur)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: box.width, height: box.height)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(theme.bubbleThem.resolved(scheme))
                }
                if let image {
                    loadedImage(image, box: box)
                        // A freshly decrypted photo fades over the placeholder
                        // (the flash read as a glitch); the fade only animates
                        // when the load path wraps the assignment in
                        // withAnimation — cache hits (every scroll-back
                        // rematerialisation) insert without animation and pop
                        // instantly, so history never shimmers.
                        .transition(.opacity)
                }
            }
            .frame(width: box.width, height: box.height)
            .trackingFrame(into: liveFrame)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onTapGesture {
                guard let image else { return }
                // An animated GIF claims the click for play/pause (as on the
                // web); everything else keeps the zoom-in lightbox click.
                if isAnimatedGIF(image) { playing.toggle() }
                else { onTap?(attachment, image, liveFrame.rect) }
            }
            // Feed cells recycle by REUSING this view's identity for a
            // different message (no per-message .id — the remount was the
            // scroll cost), so loaded state must reset when the attachment
            // changes or the previous photo would pass the task's
            // image == nil guard and stick, wrongly, forever.
            .onChange(of: attachment.id) { _, _ in
                image = nil
                blur = nil
                playing = !gifsStartPaused()
            }
            .task(id: attachment.id) {
                guard image == nil, let source else { return }
                let px = Self.decodeSize(attachment)
                if let hit = BlobImageLoader.shared.cached(source.blobID, maxPixel: px) {
                    image = hit // instant — no fade for cached rematerialisation
                    return
                }
                // Decode the BlurHash ghost first (sub-millisecond at 32px) so
                // the wait shows the photo's shape, not a grey slab.
                if let bh = attachment.bh, blur == nil,
                   let cg = await Task.detached(operation: { Blurhash.decode(bh) }).value {
                    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                    blur = PlatformImage(cgImage: cg, size: .zero)
                    #else
                    blur = PlatformImage(cgImage: cg)
                    #endif
                }
                guard let loaded = await BlobImageLoader.shared.image(source, maxPixel: px) else { return }
                withAnimation(.easeOut(duration: 0.18)) { image = loaded }
            }
            .help(attachment.name ?? "photo")
        }

        @ViewBuilder private func loadedImage(_ image: PlatformImage, box: CGSize) -> some View {
            #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            if isAnimatedGIF(image) {
                AnimatedGIFView(image: image, playing: playing)
                    .frame(width: box.width, height: box.height)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                still(image, box: box)
            }
            #else
            still(image, box: box)
            #endif
        }

        private func still(_ image: PlatformImage, box: CGSize) -> some View {
            Image(platform: image)
                .resizable()
                .scaledToFill()
                .frame(width: box.width, height: box.height)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }

        // A GIF that actually has frames to play — a single-frame "GIF" is
        // just a photo and keeps photo behaviour (SwiftUI still + lightbox).
        private func isAnimatedGIF(_ image: PlatformImage) -> Bool {
            #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            return attachment.isGIF && image.gifFrameCount > 1
            #else
            return false // iOS native beta renders GIFs as stills for now
            #endif
        }

        // chat.js: scale = min(260/w, 320/h, 1). Unknown dimensions (very old
        // payloads) get a modest square placeholder rather than a layout jump.
        private func displaySize() -> CGSize {
            guard let w = attachment.w, let h = attachment.h, w > 0, h > 0 else {
                return CGSize(width: min(200, mediaMaxWidth), height: min(200, mediaMaxWidth))
            }
            let scale = min(Double(mediaMaxWidth) / Double(w), 320.0 / Double(h), 1)
            return CGSize(width: Double(w) * scale, height: Double(h) * scale)
        }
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

// The quiet stand-in for a muted member's message (#578) — visible and
// tappable rather than silently gone, because the honest framing of a mute is
// "you stop seeing them", not "they stop existing". Tapping reveals that one
// message for the session (the container tracks reveals; a mute means muted
// across launches). Shared by the iOS and Mac feeds and their thread views —
// the web's .muted-stub, mirrored. Always a "them" row: own messages never fold.
public struct MutedMessageStub: View {
    let onShow: () -> Void

    public init(onShow: @escaping () -> Void) {
        self.onShow = onShow
    }

    public var body: some View {
        Button(action: onShow) {
            HStack(spacing: 8) {
                Text("Muted message")
                    .italic()
                    .foregroundStyle(.secondary)
                Text("Show")
                    .fontWeight(.semibold)
                    .foregroundStyle(.tint)
            }
            // Relative sizes so the pill tracks Dynamic Type / the Mac's
            // Text Size pref like every other feed line.
            .font(.footnote)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().strokeBorder(.quaternary, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // One element, one act: the whole pill is the button, spoken as such.
        .accessibilityLabel("Muted message, show")
    }
}

public extension MessageActions {
    mutating func restrictReplies(to types: GroupReplyTypes, inThread: Bool = false) {
        if inThread ? !types.allowsThread : !types.allowsQuote { onReply = nil }
        if !types.allowsThread { onReplyInThread = nil; onConvertToThread = nil }
    }
}
