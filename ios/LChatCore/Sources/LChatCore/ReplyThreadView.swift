import SwiftUI

// The lifted reply-thread view — the native twin of chat.js's chatapp-thread
// overlay, shared by the iOS and Mac containers: ONE scrolling list whose
// first message is the one the thread is about, its replies chronological
// under it, over a dimmed transcript. The panel is frosted material so the
// conversation stays visible through it, like the web's backdrop-filter glass.
//
// The root is a row, not a pinned box: a thread is a small chat window, and
// pinning its opening message above a second scroll region split the panel in
// two — a message, a rule, and an empty pane whenever nobody had replied yet.
//
// Split of responsibilities: the CONTAINER owns presentation (where the
// overlay sits, Escape/swipe wiring) and the composer contract (staging the
// root reply, re-staging after sends/edits, closing on banner-cancel); this
// view owns the panel. It renders LIVE from the model's published messages
// through the pure threadItems selector — never a cached list — so replies
// fold in as they arrive; it pages history backward looking for an unloaded
// root (capped, with the inline note standing in for it until it lands); and
// it closes itself when the whole thread is deleted underneath it.
//
// A SECOND presentation (the Mac's docked thread pane, thread-pane spec §6):
// `docked: true` renders the same panel CONTENT — header/✕, paging note, the
// message list — flush, with no dim, no floating card chrome and no drag, for
// the container to mount as a right-hand column beside its feed (the container
// supplies the column's width, divider, background and its own composer). The
// container contract above holds unchanged either way; iOS never passes the
// flag, so its overlay presentation is untouched.
public struct ReplyThreadView<Row: View>: View {
    @ObservedObject private var model: ChatFeedModel
    private let rootID: Int64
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
    private let transcript: Bool
    private let row: (ChatFeedModel.Message, _ showSender: Bool) -> Row

    // Paging history backward looking for the root (drives the inline note).
    @State private var paging = false
    // Whether the list sits at its bottom — gates the live auto-follow (a
    // reader scrolled up a long thread isn't yanked down by an arrival).
    @State private var bottomVisible = false
    // Header-drag offset for the swipe-down close.
    @State private var dragOffset: CGFloat = 0
    // The jump this view has already landed (id + the tick that asked for
    // it): landing is ONE-SHOT, so a re-appear of the replies scroll —
    // returning from the video player or a camera fullScreenCover — can't
    // re-aim at a target the reader has since scrolled away from. A fresh
    // tick (the container re-aiming) is a new request and lands again.
    @State private var landedJump: (id: Int64, tick: Int)?
    // 🤖 This view's key on the model's history-trim hold: it renders from
    // model.messages (and may have paged its root in), so a trim while it is
    // open would pull the thread out from under the reader. One key per
    // mount, so two open views can't release each other's hold.
    @State private var trimHoldKey = "replythread|" + UUID().uuidString

    public init(model: ChatFeedModel, rootID: Int64,
                isGroup: Bool, transcript: Bool = false, swipeDownCloses: Bool = false,
                docked: Bool = false,
                jumpTarget: Int64? = nil, jumpTick: Int = 0,
                onClose: @escaping () -> Void, onRootPaged: (() -> Void)? = nil,
                @ViewBuilder row: @escaping (ChatFeedModel.Message, _ showSender: Bool) -> Row) {
        self.model = model
        self.rootID = rootID
        self.isGroup = isGroup
        self.transcript = transcript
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
        Group {
            if docked {
                // Docked: the panel content fills the container's column
                // flush — the container draws the column chrome around it.
                panelContent(items)
            } else {
                ZStack {
                    // Lighter than a sheet dim: the frosted panel reads the
                    // transcript through itself, so the backdrop only needs to
                    // recede, not vanish. Tapping it leaves the thread.
                    Color.black.opacity(0.25)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onClose)
                    panel(items)
                        .padding(10)
                        .offset(y: dragOffset)
                        .opacity(dragOffset > 0 ? Double(1 - min(0.5, dragOffset / 400)) : 1)
                }
            }
        }
        // The whole thread got deleted under the open view — nothing left to
        // show (chat.js refreshThread's close-on-empty). `items` INCLUDES the
        // root, so a thread someone just started (one row, no answers yet) is
        // never empty and never auto-closes — only losing every loaded row is.
        .onChange(of: items.isEmpty) { _, empty in
            if empty, !paging { onClose() }
        }
        .task(id: rootID) { await pageInRoot() }
        .onAppear { model.setTrimHold(trimHoldKey, true) }
        .onDisappear { model.setTrimHold(trimHoldKey, false) }
    }

    // The overlay's floating card: the shared content wrapped in the frosted
    // glass chrome. The docked presentation mounts panelContent directly.
    private func panel(_ items: [ChatFeedModel.Message]) -> some View {
        panelContent(items)
        // The frosted glass (web: color-mix(var(--panel)) + backdrop blur) —
        // material adapts to light/dark for free.
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(.quaternary, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 20, y: 6)
    }

    // The panel CONTENT both presentations share: header/✕, the paging note,
    // and the one message list — root first, replies under it.
    private func panelContent(_ items: [ChatFeedModel.Message]) -> some View {
        VStack(spacing: 0) {
            // The header counts the ANSWERS, never the root — the one place
            // the tally still appears in this view, in the same words as the
            // tally that opened it (replyCountLabel: pluralised + localised).
            header(replyCount: ChatFeedModel.threadReplyCount(items, root: rootID))
            Divider()
            // With the root in the list there's no snapshot header to stand in
            // for it: while it's missing the note carries that job alone and
            // the list simply starts at the oldest loaded reply.
            if let note = note(rootLoaded: items.first?.id == rootID) {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider()
            }
            messageList(items)
        }
        // Inside the view every row already IS the thread — quotes/tallies off.
        .environment(\.inReplyThread, true)
    }

    private func header(replyCount: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Thread")
                .font(.system(size: 15, weight: .bold))
            Text(ChatFeedModel.replyCountLabel(replyCount))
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

    private func note(rootLoaded: Bool) -> String? {
        if paging { return "Loading the start of this thread…" }
        if !rootLoaded { return "The original message isn't available — showing its replies." }
        return nil
    }

    // The thread's messages as ONE list: the root is simply row 0 (with the
    // dated separator that opens any transcript), its replies under it. Same
    // grouping the feeds use, and .defaultScrollAnchor(.bottom) fills it from
    // the composer up — a thread is a chat window, so it opens like one: a
    // short one shows whole, a long one at its newest replies.
    @ViewBuilder private func messageList(_ items: [ChatFeedModel.Message]) -> some View {
        GeometryReader { geometry in
            messageScroll(items, width: geometry.size.width)
                .environment(\.chatMediaMaxWidth, min(260, max(1, geometry.size.width - 24 - (transcript ? 44 : 0))))
        }
    }

    private func messageScroll(_ items: [ChatFeedModel.Message], width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // Keyed on viewID, so a reply's echo doesn't rebuild
                    // its row (Message.viewID).
                    ForEach(Array(items.enumerated()), id: \.element.viewID) { i, m in
                        messageRow(m, previous: i > 0 ? items[i - 1] : nil)
                            .frame(width: max(0, width - 24), alignment: .leading)
                            .id(m.viewID)
                    }
                    // Fixed-height follow target, and the "at bottom" probe
                    // that gates it (same sentinel trick as both feeds).
                    Color.clear.frame(height: 1).id("thread-bottom")
                        .onAppear { bottomVisible = true }
                        .onDisappear { bottomVisible = false }
                }
                .padding(EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12))
                .threadHoverSurface()
            }
            .defaultScrollAnchor(.bottom)
            // Follow the newest reply like the feed does, but only when
            // already there (web refreshThread's follow rule).
            .onChange(of: items.last?.viewID) { _, id in
                if id != nil, bottomVisible {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("thread-bottom", anchor: .bottom)
                    }
                }
            }
            // The jump target: on the opening mount, and again whenever the
            // container re-aims an open view (the tick).
            .onAppear { landJump(proxy, items) }
            .onChange(of: jumpTick) { _, _ in landJump(proxy, items) }
        }
    }

    // Scroll the jump target into view, ONCE per request (see landedJump).
    // Rows are lazy and the view may still be sliding in, so give layout a
    // beat first; a target not in the list (paged out, deleted) is left
    // alone — the bottom anchor stands.
    private func landJump(_ proxy: ScrollViewProxy, _ items: [ChatFeedModel.Message]) {
        guard let id = jumpTarget else { return }
        if let landed = landedJump, landed.id == id, landed.tick == jumpTick { return }
        landedJump = (id, jumpTick)
        let row = items.first { $0.id == id }?.viewID ?? id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(row, anchor: .center) }
        }
    }

    @ViewBuilder private func messageRow(_ m: ChatFeedModel.Message,
                                         previous: ChatFeedModel.Message?) -> some View {
        // The feeds' exact grouping (chat.js viewItems, which the web thread
        // panel reuses): the first row — the root, when it's loaded — opens
        // with a dated separator, then day-change/15-minute rules; a run only
        // continues uninterrupted.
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
                if m.mine && !transcript { Spacer(minLength: 40) }
                row(m, (isGroup || transcript) && startsRun)
                if !m.mine && !transcript { Spacer(minLength: 40) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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

private extension View {
    // 🤖 The Mac's gather rows in this list (the container's MessageRowHover)
    // hover through one tracker for the list, like the feed's. Pointer hover
    // is a Mac thing here; iOS (and iPad pointers) get the list unchanged.
    @ViewBuilder func threadHoverSurface() -> some View {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        messageHoverSurface()
        #else
        self
        #endif
    }
}
