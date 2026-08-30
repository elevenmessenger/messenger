import SwiftUI

// 🤖 The Threads list — the native twin of the web's ▤ Threads panel
// (apps/chat.js paintThreadList): every thread in this chat, freshest first,
// one row per thread ROOT. The gap the thread pane left, in Paul's words:
// "there's no way to see a list of threads — it's hard to find a thread if I
// miss clicking the notification." A thread only exists where someone chose
// one, so a chat has a handful and they're findable — if there is somewhere to
// look. This is that somewhere.
//
// Split of responsibilities, exactly as ReplyThreadView's: the CONTAINER owns
// presentation (the Mac's right-hand column, iOS's sheet) and what a row does
// (open that thread, and dismiss this list on the way — one right dock); this
// view owns the panel. It renders LIVE from the model's published rows through
// the pure `threadListItems` selector, so a thread someone else starts while
// you're looking arrives without a reload, and the freshest thread re-sorts to
// the top as replies land.
//
// NO UNREAD DOT, deliberately — the same call the web made, for the same
// reason. Read state in this product is per CHAT and nothing else: one
// `read_marks(user_id, thread_id, last_read_at)` watermark server-side,
// `ReadState.lastSeen` natively. Opening the chat advances it past every
// thread reply in it (thread replies are ordinary messages, so they move the
// chat's last_at even though the transcript never shows them), so a dot
// derived from that would read "all caught up" the instant you glanced at the
// chat — exactly the lie this list exists to fix. Per-thread read state is a
// real feature (a watermark per root, synced like the chat one); half-inventing
// it here would put a wrong dot in front of members. Rows carry activity order
// instead — the freshest thread is simply top.
public struct ReplyThreadListView: View {
    @ObservedObject private var model: ChatFeedModel
    private let theme: ChatTheme
    /// Mac draws its own inline header (title + ✕) because the column has no
    /// other chrome; iOS passes false — the sheet's navigation bar carries the
    /// title and its Done button.
    private let showsHeader: Bool
    /// Open this thread. The container dismisses the list first (see the
    /// one-dock note above) and then opens the pane/overlay, exactly as a
    /// tally tap does.
    private let onOpen: (Int64) -> Void
    private let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Hover IS the highlight on Mac (the web row's :hover), so a pointer user
    /// can see which row they're about to open.
    @State private var hovered: Int64?

    public init(model: ChatFeedModel, theme: ChatTheme = .classic,
                showsHeader: Bool = true,
                onOpen: @escaping (Int64) -> Void,
                onClose: @escaping () -> Void) {
        self.model = model
        self.theme = theme
        self.showsHeader = showsHeader
        self.onOpen = onOpen
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                header
                Divider()
            }
            if model.threadListRows.isEmpty {
                // Only reachable with the list already open — the containers
                // hide the menu entry at zero — so this is what a member sees
                // when the last thread's replies are deleted under them.
                Text(Self.emptyNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        // Rows are keyed by their root, so a re-sort MOVES a row
                        // rather than rebuilding it — the keyboard stays where it
                        // was when a live thread jumps to the top (the web guards
                        // the same thing with threadListSignature + a focus
                        // restore).
                        ForEach(model.threadListRows) { row($0) }
                    }
                    .padding(EdgeInsets(top: 6, leading: 8, bottom: 10, trailing: 8))
                }
            }
        }
    }

    static let emptyNote: String = {
        #if os(macOS)
        "No threads in this chat. Choose “Reply in Thread” on a message to start one."
        #else
        "No threads in this chat. Choose “Reply in thread” on a message to start one."
        #endif
    }()

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Threads")
                .font(.system(size: 15, weight: .bold))
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close the threads list")
        }
        .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 10))
    }

    // One row: who started the thread, the line you recognise it by, and how
    // many replies it holds — the web's .thread-list-row, tally in its own
    // trailing column so the numbers line up down the list instead of trailing
    // ragged after snippets of every length.
    private func row(_ r: ChatFeedModel.ThreadListRow) -> some View {
        Button { onOpen(r.rootID) } label: {
            rowBody(r)
                .padding(EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10))
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        }
        .buttonStyle(RowStyle(fill: theme.bubbleThem.resolved(scheme),
                              hovered: hovered == r.rootID))
        .onHover { inside in
            if inside { hovered = r.rootID } else if hovered == r.rootID { hovered = nil }
        }
        // The accessible name says what the row DOES before the size and the
        // line, so a screen reader announces a destination rather than a
        // fragment of someone's sentence. Both visible strings are carried
        // through verbatim, so voice control still matches on the words a
        // sighted user can see (WCAG 2.5.3).
        .accessibilityLabel(Self.rowLabel(r))
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private func rowBody(_ r: ChatFeedModel.ThreadListRow) -> some View {
        // At the accessibility type sizes a name, a snippet and a tally cannot
        // share one line without the tally being squeezed off it, so the tally
        // moves under the line rather than truncating — the count is the thing
        // a reader is scanning for.
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                line(r)
                count(r)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                // The tally gets its width first and the line takes what's
                // left, so a long snippet truncates rather than squeezing the
                // number — and the numbers stay in one column down the list.
                line(r)
                count(r).layoutPriority(1)
            }
        }
    }

    private func line(_ r: ChatFeedModel.ThreadListRow) -> some View {
        (Text(Self.who(r)).font(whoFont) + Text(Self.snippet(r)).font(lineFont).foregroundColor(.secondary))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func count(_ r: ChatFeedModel.ThreadListRow) -> some View {
        Text(ChatFeedModel.replyCountLabel(r.count)) // the same string the root's tally wears
            .font(countFont)
            .foregroundStyle(.secondary)
            .monospacedDigit() // the tallies line up down the column
            .fixedSize(horizontal: true, vertical: false)
    }

    /// The author prefix, with its separator — "" when the row has no name to
    /// show (a converted chain whose root paged out).
    static func who(_ r: ChatFeedModel.ThreadListRow) -> String {
        r.name.isEmpty ? "" : r.name + ": "
    }

    /// The line the row is headed by. A CONVERTED chain whose root has scrolled
    /// out of the loaded window has no truthful stand-in (threadListItems: only
    /// a flagged reply's ref is its root's own snapshot), so the row would be a
    /// blank line above its tally — and would read "Open thread, 3 Replies," to
    /// a screen reader. Say what the thread view says in exactly the same case.
    static func snippet(_ r: ChatFeedModel.ThreadListRow) -> String {
        if !r.snippet.isEmpty { return r.snippet }
        return r.rootLoaded ? "" : "The original message isn't available"
    }

    /// The row's accessible name — the web row's aria-label, word for word.
    static func rowLabel(_ r: ChatFeedModel.ThreadListRow) -> String {
        "Open thread, \(ChatFeedModel.replyCountLabel(r.count)), \(who(r))\(snippet(r))"
    }

    // The row's own highlight: filled while the pointer is over it (the web
    // row's :hover) AND while a finger is down on it, so a tap on touch has
    // the feedback a plain button gives nowhere. ≥34pt tall, so the target
    // clears the 24px minimum with room to spare (WCAG 2.5.8).
    private struct RowStyle: ButtonStyle {
        let fill: Color
        let hovered: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(configuration.isPressed || hovered ? fill : .clear))
        }
    }

    // macOS has no Dynamic Type, so it keeps the fixed sizes the thread pane
    // and the web row use (13px line, 11px tally); iOS uses text styles, which
    // scale all the way to the accessibility sizes.
    #if os(macOS)
    private var whoFont: Font { .system(size: 13, weight: .semibold) }
    private var lineFont: Font { .system(size: 13) }
    private var countFont: Font { .system(size: 11) }
    #else
    private var whoFont: Font { .subheadline.weight(.semibold) }
    private var lineFont: Font { .subheadline }
    private var countFont: Font { .caption }
    #endif
}
