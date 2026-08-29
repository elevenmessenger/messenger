import SwiftUI

// The lifted reply-thread view — the native twin of chat.js's chatapp-thread
// overlay, shared by the iOS and Mac containers: the thread's root pinned on
// top (height-capped so a long one can't swallow the replies), its replies
// chronological below, over a dimmed transcript. The panel is frosted material
// so the conversation stays visible through it, like the web's
// backdrop-filter glass.
//
// Split of responsibilities: the CONTAINER owns presentation (where the
// overlay sits, Escape/swipe wiring) and the composer contract (staging the
// root reply, re-staging after sends/edits, closing on banner-cancel); this
// view owns the panel. It renders LIVE from the model's published messages
// through the pure threadItems selector — never a cached list — so replies
// fold in as they arrive; it pages history backward looking for an unloaded
// root (capped, with the inline loading note, falling back to the quoted
// snapshot as its header); and it closes itself when the whole thread is
// deleted underneath it.
//
// A SECOND presentation (the Mac's docked thread pane, thread-pane spec §6):
// `docked: true` renders the same panel CONTENT — header/✕, pinned root,
// paging note, reply rows — flush, with no dim, no floating card chrome and
// no drag, for the container to mount as a right-hand column beside its feed
// (the container supplies the column's width, divider, background and its
// own composer). The container contract above holds unchanged either way;
// iOS never passes the flag, so its overlay presentation is untouched.
public struct ReplyThreadView<Row: View>: View {
    @ObservedObject private var model: ChatFeedModel
    private let rootID: Int64
    /// Frozen at open (the web's threadFallback): the header stand-in while
    /// the root message isn't in loaded history.
    private let fallback: ReplyRef?
    private let theme: ChatTheme
    private let isGroup: Bool
    /// iOS opts in: dragging the header down rides the panel with the finger
    /// and releases into a close — the sheet gesture readers expect on touch.
    private let swipeDownCloses: Bool
    /// The docked presentation (see the header note): panel content only,
    /// flush in the container's column — no dim, no card, no drag.
    private let docked: Bool
    /// A reply to land ON (a jump to a reply that lives only in its thread —
    /// a search hit, a quote tap, a notification's newest unread): once the
    /// rows have laid out the list scrolls it to the centre; the container
    /// waves it through its row closure. nil = open at the newest reply, as
    /// always. Bumping `jumpTick` re-lands a target on an already-open view
    /// (the web lands inside .chatapp-thread-msgs the same way).
    private let jumpTarget: Int64?
    private let jumpTick: Int
    private let onClose: () -> Void
    /// Paging just surfaced the root — the container refreshes its staged
    /// reply banner to the live snapshot (web pageInRoot's tail).
    private let onRootPaged: (() -> Void)?
    /// One fully-wired bubble — the container passes the same MessageBubble
    /// wiring its feed uses, so reactions, attachments, context menus and
    /// lightboxes all keep working inside the view. Alignment, separators and
    /// run-grouping are this view's job.
    private let row: (ChatFeedModel.Message, _ showSender: Bool) -> Row

    @Environment(\.colorScheme) private var scheme
    // Paging history backward looking for the root (drives the inline note).
    @State private var paging = false
    // Whether the replies list sits at its bottom — gates the live auto-follow
    // (a reader scrolled up a long thread isn't yanked down by an arrival).
    @State private var bottomVisible = false
    // The pinned root's measured content height, so its box hugs a short root
    // instead of always spending the full cap.
    @State private var rootHeight: CGFloat = 0
    // Header-drag offset for the swipe-down close.
    @State private var dragOffset: CGFloat = 0
    // The jump this view has already landed (id + the tick that asked for
    // it): landing is ONE-SHOT, so a re-appear of the replies scroll —
    // returning from the video player or a camera fullScreenCover — can't
    // re-aim at a target the reader has since scrolled away from. A fresh
    // tick (the container re-aiming) is a new request and lands again.
    @State private var landedJump: (id: Int64, tick: Int)?

    public init(model: ChatFeedModel, rootID: Int64, fallback: ReplyRef?,
                theme: ChatTheme, isGroup: Bool, swipeDownCloses: Bool = false,
                docked: Bool = false,
                jumpTarget: Int64? = nil, jumpTick: Int = 0,
                onClose: @escaping () -> Void, onRootPaged: (() -> Void)? = nil,
                @ViewBuilder row: @escaping (ChatFeedModel.Message, _ showSender: Bool) -> Row) {
        self.model = model
        self.rootID = rootID
        self.fallback = fallback
        self.theme = theme
        self.isGroup = isGroup
        self.swipeDownCloses = swipeDownCloses
        self.docked = docked
        self.jumpTarget = jumpTarget
        self.jumpTick = jumpTick
        self.onClose = onClose
        self.onRootPaged = onRootPaged
        self.row = row
    }

    public var body: some View {
        // Re-derived from current state on every model publish — the view
        // never caches its list (chat.js refreshThread's rule).
        let items = ChatFeedModel.threadItems(in: model.messages, root: rootID)
        let rootLoaded = items.first?.id == rootID
        let replies = rootLoaded ? Array(items.dropFirst()) : items
        GeometryReader { geo in
            if docked {
                // Docked: the panel content fills the container's column
                // flush — the container draws the column chrome around it.
                panelContent(root: rootLoaded ? items.first : nil, replies: replies,
                             cap: geo.size.height * 0.4)
            } else {
                ZStack {
                    // Lighter than a sheet dim: the frosted panel reads the
                    // transcript through itself, so the backdrop only needs to
                    // recede, not vanish. Tapping it leaves the thread.
                    Color.black.opacity(0.25)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onClose)
                    panel(root: rootLoaded ? items.first : nil, replies: replies,
                          cap: geo.size.height * 0.4)
                        .padding(10)
                        .offset(y: dragOffset)
                        .opacity(dragOffset > 0 ? Double(1 - min(0.5, dragOffset / 400)) : 1)
                }
            }
        }
        // The whole thread got deleted under the open view — nothing left to
        // show (chat.js refreshThread's close-on-empty).
        .onChange(of: items.isEmpty) { _, empty in
            if empty, !paging { onClose() }
        }
        .task(id: rootID) { await pageInRoot() }
    }

    // The overlay's floating card: the shared content wrapped in the frosted
    // glass chrome. The docked presentation mounts panelContent directly.
    private func panel(root: ChatFeedModel.Message?, replies: [ChatFeedModel.Message],
                       cap: CGFloat) -> some View {
        panelContent(root: root, replies: replies, cap: cap)
        // The frosted glass (web: color-mix(var(--panel)) + backdrop blur) —
        // material adapts to light/dark for free.
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(.quaternary, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 20, y: 6)
    }

    // The panel CONTENT both presentations share: header/✕, the pinned root,
    // the paging note, the reply rows.
    private func panelContent(root: ChatFeedModel.Message?, replies: [ChatFeedModel.Message],
                              cap: CGFloat) -> some View {
        VStack(spacing: 0) {
            header(replyCount: replies.count)
            Divider()
            rootBox(root, cap: cap)
            Divider()
            if let note = note(rootLoaded: root != nil) {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider()
            }
            repliesList(replies)
        }
        // Inside the view every row already IS the thread — quotes/tallies off.
        .environment(\.inReplyThread, true)
    }

    private func header(replyCount: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Thread")
                .font(.system(size: 15, weight: .bold))
            Text(replyCount == 1 ? "1 reply" : "\(replyCount) replies")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close thread")
        }
        .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 10))
        .contentShape(Rectangle())
        .gesture(headerDrag)
        // The overlay is modal (it lifts over a dimmed transcript); the
        // docked pane is an ordinary sibling region, never a modal.
        .accessibilityAddTraits(docked ? [] : .isModal)
    }

    // Ride the panel with a downward header drag; release past the threshold
    // closes, anything else springs back. Header-only, so the replies scroll
    // and the root's own scroll never fight the gesture; a no-op unless the
    // container opted in (iOS — the Mac closes via ✕/Escape/dim).
    private var headerDrag: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { v in
                guard swipeDownCloses else { return }
                dragOffset = max(0, v.translation.height)
            }
            .onEnded { v in
                guard swipeDownCloses else { return }
                if dragOffset > 120 || v.predictedEndTranslation.height > 300 {
                    onClose()
                    // The container removes the view; reset for a re-open of
                    // the same struct identity.
                    dragOffset = 0
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        dragOffset = 0
                    }
                }
            }
    }

    // The pinned root: the real bubble when loaded (a keyed row, same wiring
    // as the feed — reactions and edits keep working); the quoted snapshot as
    // a stand-in while paging hunts for it. Height-capped at ~40% of the
    // panel, scrolling within itself (web .chatapp-thread-rootmsg).
    @ViewBuilder private func rootBox(_ root: ChatFeedModel.Message?, cap: CGFloat) -> some View {
        ScrollView {
            Group {
                if let root {
                    HStack(spacing: 0) {
                        if root.mine { Spacer(minLength: 40) }
                        row(root, isGroup)
                        if !root.mine { Spacer(minLength: 40) }
                    }
                } else {
                    // Root not loaded (yet): the frozen quote stands in
                    // (web .chatapp-thread-rootfall — accent left rule).
                    VStack(alignment: .leading, spacing: 2) {
                        if let name = fallback?.name, !name.isEmpty {
                            Text(name)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Text(fallback?.snippet ?? "")
                            .font(.system(size: 14))
                    }
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(theme.accent.resolved(scheme))
                            .frame(width: 3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(EdgeInsets(top: 12, leading: 12, bottom: 10, trailing: 12))
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { rootHeight = g.size.height }
                    .onChange(of: g.size.height) { _, h in rootHeight = h }
            })
        }
        // Bootstrap at the cap until measured — a too-tall first frame that
        // shrinks beats a zero-height one whose content never lays out.
        .frame(height: min(rootHeight > 0 ? rootHeight : cap, max(cap, 44)))
    }

    private func note(rootLoaded: Bool) -> String? {
        if paging { return "Loading the start of this thread…" }
        if !rootLoaded { return "The original message isn't available — showing its replies." }
        return nil
    }

    private func repliesList(_ replies: [ChatFeedModel.Message]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(replies.enumerated()), id: \.element.id) { i, m in
                        replyRow(m, previous: i > 0 ? replies[i - 1] : nil)
                            .id(m.id)
                    }
                    // Fixed-height follow target, and the "at bottom" probe
                    // that gates it (same sentinel trick as both feeds).
                    Color.clear.frame(height: 1).id("thread-bottom")
                        .onAppear { bottomVisible = true }
                        .onDisappear { bottomVisible = false }
                }
                .padding(EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12))
            }
            .defaultScrollAnchor(.bottom)
            // Follow the newest reply like the feed does, but only when
            // already there (web refreshThread's follow rule).
            .onChange(of: replies.last?.id) { _, id in
                if id != nil, bottomVisible {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("thread-bottom", anchor: .bottom)
                    }
                }
            }
            // The jump target: on the opening mount, and again whenever the
            // container re-aims an open view (the tick).
            .onAppear { landJump(proxy) }
            .onChange(of: jumpTick) { _, _ in landJump(proxy) }
        }
    }

    // Scroll the jump target into view, ONCE per request (see landedJump).
    // Rows are lazy and the view may still be sliding in, so give layout a
    // beat first; a target not among the replies (paged out, deleted) is
    // left alone — the bottom anchor stands.
    private func landJump(_ proxy: ScrollViewProxy) {
        guard let id = jumpTarget else { return }
        if let landed = landedJump, landed.id == id, landed.tick == jumpTick { return }
        landedJump = (id, jumpTick)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
        }
    }

    @ViewBuilder private func replyRow(_ m: ChatFeedModel.Message,
                                       previous: ChatFeedModel.Message?) -> some View {
        // The feeds' exact grouping (chat.js viewItems, which the web thread
        // panel reuses): the first reply opens with a dated separator, then
        // day-change/15-minute rules; a run only continues uninterrupted.
        let sep = timeSeparator(at: m.at, previous: previous?.at)
        let startsRun = sep != nil || !ChatFeedModel.sameSender(previous, m)
        if let sep {
            Group {
                if sep == .dated {
                    Text(chatDayLabel(m.at)).bold() + Text(" \(chatTime(m.at))")
                } else {
                    Text(chatTime(m.at))
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
            .padding(.bottom, 6)
        }
        if m.action {
            Text(m.text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
        } else {
            HStack(spacing: 0) {
                if m.mine { Spacer(minLength: 40) }
                row(m, isGroup && startsRun)
                if !m.mine { Spacer(minLength: 40) }
            }
            .padding(EdgeInsets(top: startsRun ? 8 : 3, leading: 0,
                                bottom: 3, trailing: 0))
        }
    }

    // Page history backward until the thread's root is loaded — bounded (the
    // web's THREAD_PAGE_CAP) so a reply deep in a huge history can't spin the
    // loader forever. Pages are contiguous: once the oldest loaded id is below
    // the root's without finding it, the root was deleted — more paging can't
    // surface it. loadOlder self-gates (ready/cooldown/exhausted), so this
    // shares the feed's scroll-back path safely.
    private func pageInRoot() async {
        guard !model.messages.contains(where: { $0.id == rootID }) else { return }
        paging = true
        for _ in 0..<5 {
            if Task.isCancelled { break } // the view closed mid-page
            if model.messages.contains(where: { $0.id == rootID }) { break }
            guard let oldest = model.messages.first?.id, oldest > rootID,
                  !model.exhausted else { break }
            await model.loadOlder()
            // loadOlder's own half-second cooldown gates re-entry; give it
            // that beat rather than burning the cap on no-op calls.
            try? await Task.sleep(nanoseconds: 550_000_000)
        }
        paging = false
        // The root may have just loaded — let the container refresh its
        // staged reply banner to the live snapshot.
        if !Task.isCancelled, model.messages.contains(where: { $0.id == rootID }) {
            onRootPaged?()
        }
    }
}
