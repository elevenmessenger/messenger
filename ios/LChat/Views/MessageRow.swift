import SwiftUI

struct MessageRow: View {
    let msg: ChatMessage
    @ObservedObject var store: ChatStore
    let replyCount: Int
    let flashing: Bool
    let maxBubbleWidth: CGFloat
    let onReply: (ChatMessage) -> Void
    let onTapQuote: (Int64) -> Void

    @State private var hovering = false

    var body: some View {
        swipeToReply(
            HStack(spacing: 6) {
                if msg.mine { Spacer(minLength: 28) }
                column.contextMenu { reactionMenu }
                if !msg.mine { Spacer(minLength: 28) }
            }
        )
        .padding(flashing ? 6 : 0)
        .background(flashing ? Color.yellow.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 12))
        .animation(.easeOut(duration: 0.3), value: flashing)
        .onHover { hovering = $0 }
    }

    // MARK: Swipe to reply (touch)

    // Mobile (touch) gets the WhatsApp/Messages affordance: drag a message to the
    // right to reply. Pointer devices use the hover button above and Mac has no
    // touch, so this is gated out of the Mac Catalyst build entirely. Mirrors the
    // web (attachSwipeReply in chat.js): a 56pt trigger, 80pt cap, and a
    // horizontal-dominant lock so it never steals the feed's vertical scroll.
#if targetEnvironment(macCatalyst)
    private func swipeToReply<Content: View>(_ content: Content) -> some View { content }
#else
    @State private var dragOffset: CGFloat = 0
    @State private var swipeEngaged: Bool?

    private static let swipeTrigger: CGFloat = 56
    private static let swipeMax: CGFloat = 80

    private func swipeToReply<Content: View>(_ content: Content) -> some View {
        // Offset first, then lay the reply arrow in the *background*: the arrow
        // stays pinned to the leading edge while the message slides off it.
        content
            .offset(x: dragOffset)
            .background(alignment: .leading) {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .foregroundStyle(.tint)
                    .padding(.leading, 12)
                    .opacity(Double(min(1, dragOffset / Self.swipeTrigger)))
            }
            .simultaneousGesture(
                // Simultaneous (not exclusive) so the ScrollView still owns
                // vertical drags; we only act on ones that read as a rightward swipe.
                DragGesture(minimumDistance: 10)
                    .onChanged { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if swipeEngaged == nil {
                            swipeEngaged = dx > 0 && abs(dx) > abs(dy) * 1.3
                        }
                        guard swipeEngaged == true else { return }
                        dragOffset = min(max(0, dx), Self.swipeMax)
                    }
                    .onEnded { _ in
                        let fire = dragOffset >= Self.swipeTrigger
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            dragOffset = 0
                        }
                        swipeEngaged = nil
                        if fire {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onReply(msg)
                        }
                    }
            )
    }
#endif

    private var column: some View {
        VStack(alignment: msg.mine ? .trailing : .leading, spacing: 3) {
            if !msg.mine {
                Text(msg.payload.name)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.leading, 10)
            }
            if let rt = msg.payload.replyTo {
                quote(rt)
            }
            if let text = msg.payload.text, !text.isEmpty {
                if let size = jumboEmojiSize(text) {
                    withReplyButton(
                        Text(text)
                            .font(.system(size: size))
                            .padding(.horizontal, 4).padding(.vertical, 2)
                    )
                } else {
                    bubble(text)
                }
            }
            if let atts = msg.payload.attachments {
                let stack = VStack(alignment: msg.mine ? .trailing : .leading, spacing: 3) {
                    ForEach(atts, id: \.id) { att in attachment(att) }
                }
                // Only the text bubble carries the button when both are present,
                // so attachment-only messages keep their hover reply affordance.
                if hasText { stack } else { withReplyButton(stack) }
            }
            if !msg.reactions.isEmpty {
                reactionChips
            }
            if replyCount > 0 {
                Text(replyCount == 1 ? "1 Reply" : "\(replyCount) Replies")
                    .font(.caption2.weight(.medium)).foregroundStyle(.tint)
            }
            Text(timeString)
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    // Hover-revealed reply affordance (pointer devices only — iPhone touch never
    // fires .onHover, so it falls back to the long-press menu). Mirrors the web.
    private var replyButton: some View {
        Button { onReply(msg) } label: {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(6)
        }
        .buttonStyle(.plain)
        .opacity(hovering ? 1 : 0)
        .disabled(!hovering)
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }

    // Pin the reply button just outside `content`, on the side away from the
    // bubble (left of my own right-aligned bubbles, right of incoming ones). The
    // overridden alignment guide butts the button's near edge against the pill's
    // far edge plus a small gap, so it tracks the *visible* content width rather
    // than the greedy max-width frame the bubble lives in.
    private func withReplyButton<Content: View>(_ content: Content) -> some View {
        let onLeading = msg.mine
        return content.overlay(alignment: onLeading ? .leading : .trailing) {
            replyButton
                .alignmentGuide(onLeading ? .leading : .trailing) { d in
                    onLeading ? d[.trailing] + 4 : d[.leading] - 4
                }
        }
    }

    private var hasText: Bool {
        if let t = msg.payload.text { return !t.isEmpty }
        return false
    }

    // MARK: Bubble

    // A message that's nothing but a handful of emoji reads better "jumbo" and
    // bubble-less, the way Messages/WhatsApp render them. Returns the point size
    // to use, or nil when the text isn't emoji-only (so it gets a normal bubble).
    private func jumboEmojiSize(_ text: String) -> CGFloat? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = trimmed.filter { !$0.isWhitespace }
        guard !chars.isEmpty, chars.count <= 6, chars.allSatisfy(\.isEmoji) else { return nil }
        switch chars.count {
        case 1: return 56
        case 2, 3: return 44
        default: return 34
        }
    }

    private func bubble(_ text: String) -> some View {
        withReplyButton(
            Text(linkified(text, mine: msg.mine))
                .tint(msg.mine ? .white : .accentColor)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(msg.mine ? Color.accentColor : Color(.secondarySystemBackground))
                .foregroundStyle(msg.mine ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 18))
        )
        // Cap wrap width *after* the overlay so the button hugs the pill, not
        // this greedy max-width frame.
        .frame(maxWidth: maxBubbleWidth, alignment: msg.mine ? .trailing : .leading)
    }

    // MARK: Reply quote

    private func quote(_ rt: ReplyTo) -> some View {
        Button { onTapQuote(rt.id) } label: {
            HStack(spacing: 6) {
                Rectangle().fill(.tint).frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(rt.name ?? "").font(.caption2.weight(.semibold)).foregroundStyle(.tint)
                    Text(rt.snippet ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .padding(6)
            .frame(maxWidth: 260, alignment: .leading)
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    // MARK: Attachment

    @ViewBuilder
    private func attachment(_ att: Attachment) -> some View {
        if att.isImage {
            AttachmentImageView(store: store, att: att, maxWidth: min(maxBubbleWidth, 320))
        } else {
            FileChip(store: store, att: att)
        }
    }

    // MARK: Reactions

    private var reactionChips: some View {
        HStack(spacing: 4) {
            ForEach(msg.reactions.filter { $0.count > 0 }, id: \.emoji) { r in
                Button { store.toggleReaction(msg.id, r.emoji) } label: {
                    Text("\(r.emoji) \(r.count)")
                        .font(.caption)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(
                            (r.mine == true ? Color.accentColor.opacity(0.2) : Color(.secondarySystemBackground)),
                            in: Capsule()
                        )
                        .overlay(Capsule().stroke(r.mine == true ? Color.accentColor : .clear, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var reactionMenu: some View {
        ForEach(kReactions, id: \.self) { emoji in
            Button {
                store.toggleReaction(msg.id, emoji)
            } label: {
                Text(store.isMine(msg.id, emoji) ? "\(emoji)  ✓" : emoji)
            }
        }
        Divider()
        Button { onReply(msg) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
    }

    private var timeString: String {
        Self.timeFormatter.string(from: msg.date)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()
}

// MARK: - Inline image with a tap-to-zoom lightbox

struct AttachmentImageView: View {
    @ObservedObject var store: ChatStore
    let att: Attachment
    var maxWidth: CGFloat = 240
    @State private var image: UIImage?
    @State private var showFull = false

    private var aspect: CGFloat? {
        if let w = att.w, let h = att.h, w > 0, h > 0 { return CGFloat(w) / CGFloat(h) }
        return nil
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable().scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .onTapGesture { showFull = true }
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(.secondarySystemBackground))
                    .frame(width: min(maxWidth, 220), height: aspect.map { min(maxWidth, 220) / $0 } ?? 150)
                    .overlay(ProgressView())
            }
        }
        .task { image = await store.loadImage(att) }
        .fullScreenCover(isPresented: $showFull) {
            if let image { Lightbox(image: image) { showFull = false } }
        }
    }
}

struct Lightbox: View {
    let image: UIImage
    let onClose: () -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(uiImage: image).resizable().scaledToFit().ignoresSafeArea()
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title).foregroundStyle(.white)
                    .padding()
            }
        }
        .onTapGesture(perform: onClose)
    }
}

// MARK: - Non-image attachment: a chip that shares the decrypted file

struct FileChip: View {
    @ObservedObject var store: ChatStore
    let att: Attachment
    @State private var shareURL: ShareURL?
    @State private var loading = false

    var body: some View {
        Button {
            Task { await prepareShare() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "paperclip")
                Text(label).lineLimit(1)
                if loading { ProgressView().scaleEffect(0.7) }
            }
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color(.secondarySystemBackground), in: Capsule())
        }
        .buttonStyle(.plain)
        .sheet(item: $shareURL) { item in ShareSheet(items: [item.url]) }
    }

    private var label: String {
        var s = att.name ?? "file"
        if let size = att.size { s += " · " + formatBytes(size) }
        return s
    }

    private func prepareShare() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        guard let data = await store.decryptedBytes(att) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(att.name ?? "file")
        do {
            try data.write(to: url, options: .atomic)
            shareURL = ShareURL(url: url)
        } catch {}
    }
}

struct ShareURL: Identifiable { let id = UUID(); let url: URL }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Helpers

extension Character {
    // True for a grapheme that is an emoji — including multi-scalar flags and
    // ZWJ sequences — but not for plain ASCII digits/`#`/`*`, which carry the
    // Emoji property only as keycap bases (value < 0x203C, single scalar).
    var isEmoji: Bool {
        if unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        guard let first = unicodeScalars.first else { return false }
        return first.properties.isEmoji && (first.value >= 0x203C || unicodeScalars.count > 1)
    }
}

// Human-readable file size, mirroring formatBytes in format.js.
func formatBytes(_ n: Int) -> String {
    if n < 1024 { return "\(n) B" }
    let units = ["KB", "MB", "GB"]
    var v = Double(n) / 1024, i = 0
    while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
    return (v < 10 ? String(format: "%.1f", v) : String(Int(v.rounded()))) + " " + units[i]
}

// Turn http(s)/www URLs into tappable links — same matching rules as
// tokenizeText in format.js, building an AttributedString so message text can't
// inject anything.
func linkified(_ text: String, mine: Bool) -> AttributedString {
    let pattern = "(https?://[^\\s<]+|www\\.[^\\s<]+)"
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
        return AttributedString(text)
    }
    let trailing = Set(".,!?;:'\")]}")
    let ns = text as NSString
    var result = AttributedString("")
    var last = 0
    for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        let r = m.range
        if r.location > last {
            result += AttributedString(ns.substring(with: NSRange(location: last, length: r.location - last)))
        }
        var url = ns.substring(with: r)
        var trail = ""
        while let c = url.last, trailing.contains(c) { trail = String(c) + trail; url.removeLast() }
        var seg = AttributedString(url)
        let href = url.lowercased().hasPrefix("http") ? url : "https://" + url
        if let u = URL(string: href) {
            seg.link = u
            seg.underlineStyle = .single
            if mine { seg.foregroundColor = .white }
        }
        result += seg
        if !trail.isEmpty { result += AttributedString(trail) }
        last = r.location + r.length
    }
    if last < ns.length { result += AttributedString(ns.substring(from: last)) }
    return result
}
