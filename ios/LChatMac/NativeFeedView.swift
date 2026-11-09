import LChatCore
import SwiftUI
import AVFoundation
import os

// Routes drop-to-attach from RootView's ONE drop surface (the window-wide
// AppKit catcher, with its SwiftUI .onDrop safety net) to the visible feed.
// Per-pane .onDrop regions can't coexist with the keep-alive ZStack: drop
// targeting resolves to the topmost region regardless of opacity or
// allowsHitTesting, so a hidden space's region either swallowed the drop
// (staging into its own composer, invisibly) or — type-gated — dead-ended
// the drag with no + badge for the pane actually on screen.
//
// Routing is PULL-based, deliberately: feeds register by pane key on mount
// and unregister on unmount, and the drop asks "which pane is selected NOW"
// at drag time. The first cut had the active feed claim/release a single
// slot on isActive flips — and a missed/coalesced onChange left the router
// unclaimed while the visible feed believed it was the owner (bitten on a
// return to an earlier space). Mount lifecycle is structural and can't be
// coalesced away; selection is read live, so there is no event ordering to
// get wrong. Main-thread only (registration comes from view lifecycle,
// delivery from the drop surface).
//
// The payload is the drag PASTEBOARD, not [NSItemProvider]: the AppKit
// catcher only ever has the pasteboard, and it carries every drag shape the
// feed stages (file URLs, file promises, raw image data) — plus the drop's
// LOCATION, since one window-wide region can't itself say where a drop
// landed and the feed needs that to pick a composer (see dropTarget(at:)).
final class PaneDropRouter {
    static let shared = PaneDropRouter()
    private struct Entry {
        let token: UUID
        let handler: (NSPasteboard, CGPoint) -> Void
    }
    // Keyed by the pane's instance origin — hidden panes stay registered
    // (they stay mounted); selection picks between them at drop time.
    private var entries: [String: Entry] = [:]

    func register(_ key: String, token: UUID,
                  handler: @escaping (NSPasteboard, CGPoint) -> Void) {
        Logger.identity.info("drop router: register \(key, privacy: .public)")
        entries[key] = Entry(token: token, handler: handler)
    }
    // Token-checked so a within-pane thread switch can't misfire: the old
    // feed's onDisappear may land after the new feed registered the same key.
    func unregister(_ key: String, token: UUID) {
        guard entries[key]?.token == token else { return }
        Logger.identity.info("drop router: unregister \(key, privacy: .public)")
        entries[key] = nil
    }
    // Drives the drag's + badge: no registered feed for the selected pane
    // (locked pane, default-command thread, first-run) → the window rejects
    // the drag, matching the old empty-type-list gate.
    func canDrop(over key: String?) -> Bool {
        key.flatMap { entries[$0] } != nil
    }
    // Why canDrop said no, for the drop zone's refusal log line. The drag is
    // refused on entry, before any performDrop, so the "drop bounced" line
    // never fires for it. Names only: pane keys are window id + space origin.
    func refusalReason(over key: String?) -> String {
        guard let key else { return "no chat selected" }
        return "no feed registered for \(key) (\(entries.count) registered)"
    }
    /// `point` is where the file was dropped, in SwiftUI `.global` space
    /// (top-left origin, measured from the window's content view) — the space
    /// `LiveFrame.rect` answers in, so the receiving feed can test it against
    /// its tracked frames with no further conversion. Both drop surfaces
    /// convert into it once, at their own edge (RootView).
    func deliver(_ pasteboard: NSPasteboard, at point: CGPoint, over key: String?) -> Bool {
        guard let key, let entry = entries[key] else {
            Logger.identity.error("drop router: no feed for \(key ?? "<no selection>", privacy: .public) — drop bounced")
            return false
        }
        Logger.identity.info("drop router: deliver to \(key, privacy: .public) at \(Self.pt(point), privacy: .public)")
        entry.handler(pasteboard, point)
        return true
    }

    // Points/rects for the log lines — rounded, so a `log show` read of a
    // misrouted drop is legible at a glance.
    static func pt(_ p: CGPoint) -> String { String(format: "(%.0f, %.0f)", p.x, p.y) }
    static func rc(_ r: CGRect) -> String {
        String(format: "(%.0f, %.0f, %.0f×%.0f)", r.minX, r.minY, r.width, r.height)
    }
}

// One thread's natively-folded feed — the real native chat surface (mounted by
// the takeover's NativeChatView and the Debug diff pane alike), rendered with
// the shared MessageBubble leaf views.
// leaf view (LChatCore). Own view so the ChatFeedModel's lifetime is tied
// (via .id above) to the picked thread.
struct NativeFeedView: View {
    @StateObject private var model: ChatFeedModel
    @Environment(\.chatFontSize) private var chatFontSize
    private let isGroup: Bool
    private let roster: [RosterEntry]
    private let myUserId: String
    // A bot in the thread is what makes /commands answerable (web threadHasBot).
    // 🤖 Derived on read, not in init: the container re-inits this view on
    // every ThreadStore/MacAppState publish (most of which the Equatable
    // conformance below then skips), so a roster scan there ran per publish
    // per mounted feed. Agents are few, so filtering on them first keeps the
    // read cheap.
    private var hasBot: Bool {
        roster.contains { $0.isAgent && thread.members.contains($0.user_id) }
    }
    // The message a quote-tap jumped to does a little dance so the eye lands on
    // it. danceTick retriggers the animation even for the same target.
    @State private var danceID: Int64?
    @State private var danceTick = 0
    // RootView keeps every opened instance's pane MOUNTED at opacity 0, so the
    // table's closures (paging, hover) must only act for the pane actually on
    // screen. A box, not view state, so a closure that outlives this struct
    // reads the live value; ObservableObject with no @Published so
    // @StateObject pins one instance across re-inits.
    private final class PaneActivity: ObservableObject {
        var isActive = true
    }
    @StateObject private var pane = PaneActivity()

    private let mentionAvatar: (String) -> AvatarSource?

    private let isActive: Bool
    @AppStorage("nativeTheme") private var themeName = "classic"
    private var theme: ChatTheme { .named(themeName) }
    @Environment(\.colorScheme) private var scheme

    init(model: ChatFeedModel, thread: ChatThread, myUserId: String, isGroup: Bool,
         isActive: Bool = true, roster: [RosterEntry],
         instance: SavedInstance? = nil, instanceKeyB64: String? = nil,
         store: ThreadStore? = nil,
         app: MacAppState,
         mentionAvatar: @escaping (String) -> AvatarSource?,
         onReopenDM: (() async -> LChatAPI.ReopenDM)? = nil,
         onMutePerson: ((String, Bool) -> Void)? = nil,
         onReport: ((ChatFeedModel.Message) -> Void)? = nil,
         onSettled: (() -> Void)? = nil,
         onMemberProfile: ((String) -> Void)? = nil) {
        // The model arrives PARKED (NativeFeedModelCache) — folded messages and
        // a live socket survive leaving the chat, so re-opening never flashes.
        _model = StateObject(wrappedValue: model)
        // EVERY open starts hidden until the table has stopped moving
        // (settleTable) — newest row or saved position alike. Revealing from
        // the first frame ("instant") showed rows correcting their heights as
        // a visible jump on every switch (Paul's report, twice); a beat of
        // pane background reads as a fast render, a jump reads as broken.
        _settled = State(initialValue: false)
        // 🤖 The table opens on the saved position (the row's top as a
        // fraction of the viewport). Inside the autoclosure, so only the
        // first init of a mount builds the controller.
        _table = StateObject(wrappedValue: Self.tableController(
            anchor: instance.flatMap { app.feedScrollAnchors[$0.id + "|" + thread.id] }, model: model))
        // 🤖 Whatever was left unsent here — this session or a previous
        // one — comes back: the string for the binding, the styled runs for
        // the field, the uploaded attachments as ready chips (their
        // thumbnails load from the blob in onAppear).
        if let instance,
           let parked = ComposerDraftStore.shared.draft(instance: instance.id, thread: thread.id,
                                                        keyB64: thread.threadKeyB64) {
            _draft = State(initialValue: parked.text)
            let controller = MacComposerController()
            controller.restoring = parked.rich
            _composerController = State(initialValue: controller)
            _staged = State(initialValue: parked.attachments.map {
                Staged(name: $0.name ?? "file", isImage: $0.isImage, progress: 1, attachment: $0)
            })
        }
        self.isGroup = isGroup
        self.isActive = isActive
        self.roster = roster
        self.myUserId = myUserId
        self.mentionAvatar = mentionAvatar
        self.appIntro = thread.appId.flatMap { AppChatProjection.intros[$0] }
        // The thread's app-local verbs for the "/" typeahead (/add in To-do),
        // then the command-host verbs (/emoji) — every native composer offers
        // what the per-thread command webview can answer (see sendDraft).
        self.appCommands = AppDefaultCommand.localCommands(appID: thread.appId) + WebPanelCommands.catalog
        self.threadID = thread.id
        // The command host needs the full thread (key) + instance to seed its
        // webview; nil (a mount without an instance) just disables forwarding.
        self.thread = thread
        self.instance = instance
        self.instanceKeyB64 = instanceKeyB64
        self.store = store
        self.app = app
        self.onReopenDM = onReopenDM
        self.onMutePerson = onMutePerson
        self.onReport = onReport
        self.onSettled = onSettled
        self.onMemberProfile = onMemberProfile
    }

    // 🤖 Park the main composer's draft for this thread (ComposerDraftStore),
    // so switching chats and back finds it as you left it. An in-flight edit
    // is an existing message's text, not a draft — never parked, or coming
    // back would offer it as a new message.
    private func parkDraft(_ text: String, rich: NSAttributedString?) {
        guard editingID == nil, let instance else { return }
        ComposerDraftStore.shared.save(text: text, rich: rich,
                                       attachments: staged.compactMap(\.attachment),
                                       instance: instance.id, thread: thread.id,
                                       keyB64: thread.threadKeyB64)
    }

    // 🤖 A restored chip has its attachment but no local thumbnail (the
    // picked file is long gone) — draw it from the uploaded blob instead,
    // through the feed's own loader and cache. Video chips show the poster.
    private func loadRestoredPreviews() {
        for s in staged where s.preview == nil {
            guard let att = s.attachment else { continue }
            let target = att.isVideo ? att.poster.map { Attachment(id: $0, type: "image/jpeg") } : att
            guard let target, att.isImage || att.isVideo, let source = model.blobSource(target) else { continue }
            let id = s.id
            Task {
                let image = await BlobImageLoader.shared.image(source, maxPixel: feedImageMaxPixel)
                if let i = staged.firstIndex(where: { $0.id == id }) { staged[i].preview = image }
            }
        }
    }

    // The app-thread's default command (To-do: plain text adds a to-do) —
    // the web's defaultCommandFor, so every composer routes identically.
    private var defaultCommand: AppDefaultCommand.Spec? {
        guard thread.appId != nil else { return nil } // skip the roster read
        return AppDefaultCommand.spec(appID: thread.appId, hasBot: hasBot)
    }
    private let appCommands: [(name: String, desc: String)]

    private let threadID: String
    private let thread: ChatThread
    private let instance: SavedInstance?
    private let instanceKeyB64: String?
    // For the command host's needAppThread answers (open-or-create a personal
    // app thread) — nil just leaves cross-thread commands unresolved.
    private let store: ThreadStore?
    // The closed banner's Reopen (#578) — routed through the mounting view's
    // ThreadStore so the sidebar row updates with the composer. nil (a mount
    // without a store, e.g. the Debug pane) just hides the button's action.
    private let onReopenDM: (() async -> LChatAPI.ReopenDM)?
    // Mute/unmute a message's sender (#578) — the container (NativeChatView)
    // routes it to ThreadStore.setPersonMuted; nil hides the menu item.
    private let onMutePerson: ((String, Bool) -> Void)?
    // Report a message's sender to the admins (#578) — the container owns the
    // sheet (it holds the ThreadStore with the roster + keys to seal to);
    // nil hides the menu item.
    private let onReport: ((ChatFeedModel.Message) -> Void)?
    // Fired every time the feed's position verifiably lands (settled flips
    // true) — the chat switcher uses it to drop the outgoing feed it holds
    // over the settle beat.
    private let onSettled: (() -> Void)?
    // A tapped @mention chip — the container opens the member's profile card.
    private let onMemberProfile: ((String) -> Void)?

    // The companion app's start-of-history intro (chatIntro on the web),
    // shown above the earliest message once all history is loaded.
    private let appIntro: String?

    // The lightbox lives on MacAppState (RootView overlays it window-wide).
    // 🤖 A plain reference, deliberately NOT observed: every MacAppState
    // publish (⌘K rows, palette, selection, menu ticks) used to re-run this
    // body — O(loaded history) — in every mounted space. Writes go straight
    // through it; the few app values the feed reacts to are watched by the
    // tiny FeedAppSignals child instead, whose body is all that re-runs.
    private let app: MacAppState
    // Transient status-bar line while a video/file fetches ("nothing happened"
    // is worse than a quiet caption; the web shows a radial ring here).
    @State private var busyText: String?
    // A default command's push-back line ("when should I remind you?") — its
    // OWN slot, not busyText: the upload paths clear busyText on their own 3s
    // timers and would wipe an unrelated instruction. The generation counter
    // makes every clear timer cancel-safe (a re-shown identical prompt must
    // not be wiped by the previous showing's timer), and dcRouting keeps one
    // async routing in flight at a time (no double-created reminders).
    @State private var routeNotice: String?
    @State private var routeNoticeGen = 0
    @State private var dcRouting = false
    // The feed's inline status line (FeedNoteBar, above the transcript): a
    // jump that has to page history back for its target says so, and says why
    // when it can't reach it. `revealing` is the target of the walk in flight
    // — one at a time, so a second tap can't stack walks.
    @State private var feedNote: String?
    @State private var feedNoteGen = 0
    @State private var revealing: Int64?
    // The thread's COMMAND HOST — the hidden per-thread webview that runs
    // mini-app slash commands (/emoji) and shows their panels; the panel
    // reveals the webview above the composer (see CommandPanelWebView.swift).
    @State private var commandHost: CommandHost?
    // This thread's commandItems() rows (the host reports them once ready) —
    // they feed the "/" typeahead and the forward-or-send routing decision.
    @State private var hostRows: [CommandRow] = []
    @State private var panelVisible = false
    @State private var panelHeight: CGFloat = 240
    @State private var panelAnimates = true // the open post's animate flag, reused on close
    // The native composer's draft — cleared only when a send actually reaches
    // the server (model.send returns false on a down socket, keeping the text).
    @State private var draft = ""
    @State private var integrityReport: String?   // /integrity read-out (tamper evidence)
    // A message's "Convert to thread" action: the chain to move, held while the
    // confirm is up. The ids are snapshotted at the click, so what moves is what
    // the person was looking at — not a set re-derived after the fact.
    @State private var convertTarget: ConvertTarget?
    struct ConvertTarget: Identifiable {
        let root: Int64
        let ids: [Int64]
        var id: Int64 { root }
    }
    // Plain @State: MacComposerField drives first responder from it directly.
    @State private var composerFocused = false
    // Programmatic edits (typeahead splice, panel inserts) act on the view via
    // the controller, so the caret survives them.
    @State private var composerController = MacComposerController()
    @AppStorage("formatAsYouType") private var formatAsYouType = true
    // Attachments staged on the draft (Staged is file-scope, shared with
    // MessageComposerBar, which renders the chips; the upload pipeline that
    // fills them stays here — the window drop zone feeds it).
    @State private var staged: [Staged] = []
    // Send pressed mid-upload (the web's PR #269): the button swaps its arrow
    // for a spinner and the message goes out the moment the uploads finish.
    @State private var sendQueued = false
    // Staged reply target / message being edited (the composer banners).
    @State private var replyTo: ReplyRef?
    @State private var editingID: Int64?
    // The open reply-thread view's root id (nil = closed).
    @State private var threadRootID: Int64?
    // Is the Threads list showing in the right dock? (It and the thread pane
    // share that one column — see the body.) It takes the caret while it's up,
    // so Escape closes it rather than reaching the composer underneath.
    @State private var showThreadList = false
    @FocusState private var threadListFocused: Bool
    // A jump whose target lives only in its thread (search hit, media-sheet
    // jump): the pane's row to land on + its wave — the feed's danceID/
    // danceTick twins for the thread surface (jumpIntoThread).
    @State private var threadJump: Int64?
    @State private var threadJumpTick = 0
    @State private var threadDanceID: Int64?
    @State private var threadDanceTick = 0
    // Mac v1: the reply thread always DOCKS (thread-pane spec §6) — a flush
    // right-hand pane inside the chat surface, Slack-style, with its own
    // composer. The lifted-overlay path is kept intact below (it's iOS's
    // presentation, and the escape hatch if docking ever grows a width
    // fallback) but is unreachable while this stays constant true.
    private let threadDocked = true
    // The docked pane's OWN composer state — a second container state set,
    // exactly what the MessageComposerBar extraction (slice 4) was for. No
    // replyTo twin: the pane's reply target is fixed (the thread root,
    // derived fresh at send), so nothing user-armed lives here.
    @State private var paneDraft = ""
    @State private var paneFocused = false
    @State private var paneController = MacComposerController()
    @State private var paneStaged: [Staged] = []
    @State private var paneSendQueued = false
    @State private var paneEditingID: Int64?
    @State private var paneBusyText: String?
    // This surface's message menus, keyed by message id, so ⌘T can pop the one
    // belonging to the right bubble (issue #392). A plain reference handed down
    // the Environment: the catchers register themselves as they mount, and
    // nothing here ever observes it.
    // One per surface, never shared: a message showing in BOTH the feed and an
    // open reply-thread view has a catcher in each, and a single scope would
    // hand ⌘T whichever mounted last.
    @State private var menuScope = MessageMenuScope()
    @State private var threadMenuScope = MessageMenuScope()
    // The DOCKED THREAD PANE's window frame, so a drop can be routed by
    // where it landed. A LiveFrame: read lazily, only when a drop lands
    // (dropTarget(at:)), never tracked with a per-frame onChange (window-
    // resize churn — #899). Its anchor dies with the pane, so a closed
    // thread reads .zero — and an empty rect contains nothing, which is
    // exactly "everything goes to the channel composer".
    @State private var threadPaneFrame = LiveFrame()
    // Identifies this feed's registration on the shared drop router, so a
    // stale unregister (a thread switch's old feed disappearing after the new
    // one registered the same pane key) can't evict the rightful receiver.
    @State private var dropToken = UUID()
    // Use the viewport minus equal 14pt margins on either side.
    // Timestamp space is only needed while timestamps are revealed.
    // State, not a frame-store read: window resizes must re-render the rows.
    static let timeGutter: CGFloat = 44
    @State private var stageWidth: CGFloat = 368

    private func updateStageWidth(_ width: CGFloat) {
        // Quantise wider panes to 16pt steps to limit rewrapping during a
        // divider drag. Narrow panes use every point to keep margins equal.
        let raw = min(660, max(0, width - 28))
        let stepped = width < 480 ? raw : (raw / 16).rounded(.down) * 16
        if stepped != stageWidth { stageWidth = stepped }
        if width > 0, !stageKnown { stageKnown = true }
    }

    // The clip currently downloading + its 0…1 progress; drives the radial
    // ring on its card. Shown only once the fetch outlives the web's 150ms
    // grace, so a cached/fast load never flashes an empty ring.
    @State private var videoDownload: (id: String, progress: Double)?

    // Both columns are bounded by the actual chat viewport. Content's old
    // measured width must never enlarge the split during a thread transition.
    static func columnWidths(available: CGFloat, hasDock: Bool) -> (feed: CGFloat, dock: CGFloat) {
        let width = max(0, available)
        guard hasDock else { return (width, 0) }
        guard width >= 720 else { return (0, width) }
        let dock = min(480, max(320, width * 0.4))
        return (width - dock - 1, dock)
    }

    var body: some View {
        GeometryReader { geometry in
            let hasDock = (threadRootID != nil && threadDocked) || showThreadList
            let widths = Self.columnWidths(available: geometry.size.width, hasDock: hasDock)
            HStack(spacing: 0) {
                feedAndComposer
                    // 🤖 Hidden (a narrow window gives the dock the whole
                    // width), the column keeps a real width, parked wholly
                    // off the leading edge, instead of a zero-width frame:
                    // squeezed to 0, its scroll view still took its ~160pt
                    // minimum CENTRED on the frame — overlapping the dock's
                    // first 80pt — and re-wrapped every row at that width (a
                    // one-message feed measured 7,064pt tall), a layout pass
                    // nobody could see. Caught by RevealedFeedTests'
                    // testOpeningReplyDockDoesNotExpandOrOverlapTheFeed.
                    .frame(width: widths.feed > 0 ? widths.feed : geometry.size.width)
                    .frame(width: widths.feed, alignment: .trailing)
                    .clipped()
                    .opacity(widths.feed > 0 ? 1 : 0)
                    .allowsHitTesting(widths.feed > 0)
                    .accessibilityHidden(widths.feed == 0)
                    // 🤖 A hidden space's feed stays mounted under the
                    // visible one (RootView's keep-alive ZStack): its row
                    // hover must not answer the visible feed's pointer.
                    .messageHoverActive(isActive)
                // The docked thread pane (thread-pane spec §6): a flush right
                // column INSIDE the chat surface, beside the feed — never over
                // it. Insertion/removal animates with openThread/closeThread's
                // withAnimation; the lifted-overlay presentation is the kept
                // !threadDocked path inside feedAndComposer.
                // The Threads list takes the SAME dock: there is only one, so the
                // list and a thread are never both readable (the web made exactly
                // this trade). Opening a thread from a row therefore drops the
                // list as the thread arrives — which is what you'd want anyway:
                // you came to find a thread, you found it.
                //
                // The list only BORROWS the dock, though: it lays OVER the open
                // pane rather than replacing it, so a thread you were mid-reply in
                // keeps its half-typed text — bold runs, caret and undo included —
                // while you look something up, and closing the list hands it
                // straight back. (Replacing the pane looked equivalent because the
                // draft string lives on THIS view, but the rich content lives in
                // the composer's own text storage, which dies with the view: the
                // reply would come back plain, with the caret at the end and the
                // undo stack gone. The web's panel evicts the thread outright for
                // the same reason — its pane composer dies with the DOM node.)
                // ONE right column, whatever is standing in it. The list and the
                // pane used to be separate branches, so opening a thread from a
                // row removed one column and inserted another — and the feed
                // reflowed wide and back in the gap between them. Kept as a single
                // container, the column never leaves: only its contents cross-fade,
                // and the transition below is just for the column itself arriving
                // or leaving.
                if hasDock {
                    if widths.feed > 0 { Divider().frame(width: 1) }
                    ZStack {
                        if let rootID = threadRootID, threadDocked {
                            threadPane(rootID)
                                .accessibilityHidden(showThreadList) // covered: not in the reading order
                                // Nor does it hover rows from under the list.
                                .messageHoverActive(isActive && !showThreadList)
                                // Explicitly a FADE, not the default. Inserted
                                // inside a withAnimation, SwiftUI otherwise
                                // animates the new subtree's own geometry — the
                                // composer measuring its field, the scroll view
                                // taking its size — and the pane visibly grows
                                // into place. The column is already the right
                                // size; only the contents should change.
                                .transition(.opacity)
                        }
                        if showThreadList { threadListPane.transition(.opacity) }
                    }
                    .frame(width: widths.dock)
                    .clipped()
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .onAppear { updateStageWidth(widths.feed) }
            .onChange(of: widths.feed) { _, width in updateStageWidth(width) }
        }
        .alert("Integrity check", isPresented: .init(
            get: { integrityReport != nil }, set: { if !$0 { integrityReport = nil } })
        ) {
            Button("OK", role: .cancel) { integrityReport = nil }
        } message: {
            Text(integrityReport ?? "")
        }
        // "Convert to thread" confirms, because it reorganises the chat for
        // EVERYONE and, in v1, can't be undone. One wording for all three
        // platforms (ChatFeedModel.convertConfirm).
        .alert("Convert to Thread", isPresented: .init(
            get: { convertTarget != nil }, set: { if !$0 { convertTarget = nil } }),
            presenting: convertTarget
        ) { target in
            Button("Cancel", role: .cancel) { convertTarget = nil }
            Button("Move") {
                // A conversion that can't reach the server has to SAY so:
                // nothing about a failed one is visible — the chain stays where
                // it was, exactly as if nobody had converted anything — so
                // after confirming a one-way act the reader would be left
                // believing it happened. The inline note bar, never a toast.
                if !model.convertToThread(root: target.root, ids: target.ids) {
                    showFeedNote("Those replies didn't move — you're offline.")
                }
                convertTarget = nil
            }
        } message: { target in
            Text(ChatFeedModel.convertConfirm(target.ids.count))
        }
        .task(id: instance?.id) {
            if let instance { await NativeFeedModelCache.shared.pollIntegrity(for: instance) }
        }
        .onAppear {
            model.start() // idempotent — a parked model is already live
            // 🤖 A mounted feed never has its history trimmed under it.
            // Released at park (onDisappear).
            model.setTrimHold(mountTrimHoldKey, true)
            pane.isActive = isActive
            registerForDrops()
            installProjector()
            composerController.onEdited = { rich in parkDraft(rich.string, rich: rich) }
            loadRestoredPreviews()
        }
        // An upload landing, a chip removed, the strip cleared by a send.
        .onChange(of: staged.compactMap(\.attachment)) { _, _ in
            parkDraft(draft, rich: composerController.view?.textStorage)
        }
        .onChange(of: isActive) { _, active in
            pane.isActive = active
            // Release or claim the composer with the pane: a hidden pane's
            // stale focused=true would keep async-stealing first responder
            // from the visible pane's field (the old @FocusState dropped
            // itself automatically; the representable's @State cannot).
            // With a docked thread open, the claim goes to ITS bar — the
            // surface the reader was working in.
            let paneOpen = threadDocked && threadRootID != nil
            composerFocused = active && !paneOpen
            paneFocused = active && paneOpen
        }
        .onDisappear {
            // Deliberately NOT model.stop(): parked models keep their socket
            // (the FeedWebCache rule); the cache's eviction stops them.
            // Save where the reader is, for the next open of this chat.
            captureAnchor()
            // 🤖 Park-time trim: with this feed gone and the reader's anchor
            // just captured (a scrolled-away reader keeps an anchor hold —
            // storeAnchor), the parked model sheds the history it no longer
            // needs, so switching back renders a fresh-open-sized list.
            // The model refuses while any hold, jump walk or page is live.
            // The trim itself waits a turn: child teardown order isn't
            // guaranteed, and a docked reply thread's hold may not have
            // released yet (a same-thread remount re-holds before then).
            model.setTrimHold(mountTrimHoldKey, false)
            let parked = model
            DispatchQueue.main.async { parked.trimHistoryIfIdle() }
            if let key = instance?.origin {
                PaneDropRouter.shared.unregister(app.paneKey(key), token: dropToken)
            }
        }
        // Drop-to-attach is NOT a per-feed .onDrop: every visited space stays
        // alive in RootView's ZStack, and drop-region resolution picks the
        // topmost region regardless of opacity/allowsHitTesting — a hidden
        // pane's region either stole the drop (staging into the wrong space's
        // composer) or, gated, dead-ended the drag with no + badge at all.
        // Instead RootView owns the ONE drop surface for the whole window
        // and PaneDropRouter (top of file) hands each drop to whichever
        // registered feed belongs to the pane selected at drag time.
        // @mentions: the roster index bubbles style "@Name" runs against
        // (feed rows and the reply-thread view alike), and the chip-tap
        // interception — a MentionLink URL opens the member's profile card;
        // every real link keeps the system route.
        .environment(\.mentionIndex, model.mentionIndex)
        .environment(\.openURL, mentionOpenURL)
    }

    private var mentionOpenURL: OpenURLAction {
        OpenURLAction { url in
            guard let uid = MentionLink.uid(from: url), let onMemberProfile
            else { return .systemAction }
            onMemberProfile(uid)
            return .handled
        }
    }

    // 🤖 The transcript is an AppKit table (FeedTableView,
    // docs/feed-engine-spec.md); the SwiftUI stack it replaced is gone.
    @StateObject private var table: FeedTableController

    private static func tableController(anchor: NativeFeedModelCache.FeedScrollAnchor?,
                                        model: ChatFeedModel) -> FeedTableController {
        let c = FeedTableController()
        if let anchor {
            c.initialAnchor = FeedTableAnchor(id: model.viewID(for: anchor.rowID), fraction: anchor.fraction)
        }
        return c
    }
    @State private var tableRows = FeedTableRows()
    // 🤖 Gather's row hover in the table: the same one-tracker-per-feed
    // design, driven by the table's single tracking area (FeedTableController.
    // onHoverRow) — the cells are separate hosting views, so they can't share
    // a coordinate space with a SwiftUI tracking view.
    @StateObject private var tableHover = MessageHoverTracker()
    // 🤖 The table gets no rows until the stage width has been measured once
    // this mount: rows built at the 368pt placeholder all re-wrap a moment
    // later — the "messages kind of jump" on every switch (Paul, 2026-11-05).
    @State private var stageKnown = false
    @State private var tableLoadingOlder = false

    static func showsMessage(_ message: ChatFeedModel.Message, themeName: String) -> Bool {
        themeName != "gather" || !(message.raw.join?.isEmpty == false || message.raw.left == true)
    }

    private var visibleFeedMessages: [ChatFeedModel.Message] {
        guard themeName == "gather" else { return model.feedMessages }
        Self.noteGatherFilter()
        return model.feedMessages.filter { Self.showsMessage($0, themeName: themeName) }
    }

    // 🤖 The questions the feed asks most — "which is the newest shown row",
    // "is this row shown" — answered by a scan of the fold, never by
    // building the shown list. Under gather visibleFeedMessages is a fresh
    // filtered copy of the whole loaded history (~20 whole-history filters
    // per thread switch when everything asked it — docs/performance.md). The
    // full list is built only where the rows need it (tableTranscript).
    private func shows(_ m: ChatFeedModel.Message) -> Bool {
        Self.showsMessage(m, themeName: themeName)
    }

    private var lastVisibleMessage: ChatFeedModel.Message? {
        model.feedMessages.last(where: shows) // from the end: the newest is almost always shown
    }

    private func feedShows(_ id: Int64) -> Bool {
        model.feedMessages.contains { $0.id == id && shows($0) }
    }

    // 🤖 The five MacAppState signals this feed answers, watched by a
    // zero-size child (FeedAppSignals) so only IT observes MacAppState (see
    // the app property).
    private var appSignals: FeedAppSignals {
        FeedAppSignals(
            // Search hits land on their message: page history until the
            // target is loaded, then jump-and-wave.
            onJump: { consumeJump() },
            // The header kebab's Threads row (a view up — see MacAppState).
            onThreadList: { consumeThreadListRequest() },
            // ⌘R / ⌘T (Message ▸ Reply to / React to Latest Message, issue
            // #392) — the web feed's two keyboard message verbs, which the Mac
            // never had. Both act on the surface in FRONT of the reader: the
            // reply-thread view's messages while it's open, the feed's
            // otherwise.
            onReplyLatest: {
                guard isActive, !model.dmClosed,
                      let m = ChatFeedModel.latestReplyTarget(in: hotkeyMessages) else { return }
                // With the docked pane open the thread's composer IS the
                // pane's bar — ⌘R just puts the caret there (its fixed reply
                // already targets the root); the overlay path stages on the
                // channel bar as before.
                if threadDocked, threadRootID != nil {
                    paneFocused = true
                } else {
                    startReply(m)
                }
            },
            // ⇧⌘R (Message ▸ Reply in Thread to Latest Message) — ⌘R's
            // thread-pane twin, same gate and same "latest" read: the pane's
            // messages while it's open (so it resolves to the open thread and
            // just refocuses), the feed's otherwise (opens that message's
            // thread, root-resolved like the menu verb).
            onReplyInThreadLatest: {
                guard isActive, !model.dmClosed,
                      let m = ChatFeedModel.latestReplyTarget(in: hotkeyMessages) else { return }
                replyInThread(m)
            },
            onReactLatest: {
                guard isActive,
                      let m = ChatFeedModel.latestReactionTarget(in: hotkeyMessages) else { return }
                // The menu hangs off the bubble, so the bubble has to be on
                // screen — and materialised at all, or there's no catcher to
                // pop it from. A feed scrolled back into history scrolls first
                // and pops once the row has landed. (The thread view scrolls
                // itself and opens at the bottom, so it's exempt.)
                let scope = threadRootID == nil ? menuScope : threadMenuScope
                if threadRootID == nil, !table.isRowVisible(id: m.viewID) {
                    table.scrollIntoView(id: m.viewID)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        scope.popUpMenu(for: m.id)
                    }
                    return
                }
                // Never straight from the onChange: popping runs a modal
                // tracking loop, and this one is still inside a view update.
                DispatchQueue.main.async { scope.popUpMenu(for: m.id) }
            })
    }

    // 🤖 The transcript: an AppKit table (FeedTableView). It holds every
    // loaded row (it only draws what's on screen), keeps its own follow
    // state, and lands arrivals and jumps in one pass. Rows are hosted in
    // AppKit cells, outside this view's SwiftUI tree, so the environment they
    // read is handed to them here. It extends beneath the frosted header and
    // the composer, resting clear of them through its content insets, so
    // messages scroll under both.
    private var tableTranscript: some View {
        let _ = Self.noteFeedPass()
        let feed = stageKnown ? visibleFeedMessages : []
        // 🤖 Patched from the model's change log, not rebuilt: an arrival
        // builds ONE row key (FeedTableRows). Everything a row key reads from
        // outside its message is in the globals, so a change there rebuilds.
        let items = tableRows.update(
            count: feed.count, revision: model.feedRevision,
            changes: { model.feedChanges(since: $0) },
            globals: TableRowGlobals(chatFontSize: chatFontSize, scheme: scheme,
                                     stageWidth: stageWidth,
                                     themeName: themeName, isGroup: isGroup,
                                     replyTypes: thread.allowedReplyTypes,
                                     downloadID: videoDownload?.id,
                                     downloadProgress: videoDownload?.progress,
                                     danceID: danceID, danceTick: danceTick,
                                     roster: roster, rowInputs: model.rowInputsRevision)
        ) { i in
            FeedTableItem(id: feed[i].viewID, key: TableRowKey(
                row: rowKey(feed[i], previous: i > 0 ? feed[i - 1] : nil),
                chatFontSize: chatFontSize, scheme: scheme))
        }
        // 🤖 The typing bubble is a PERMANENT last row, near-zero height while
        // nobody types (the iOS feed's lesson): typing beats come constantly
        // in agent chats, and a row that came and went made every one a
        // structural change. Arrivals land just above it.
        let typing = TypingRowKey(names: model.typing, isGroup: isGroup, themeName: themeName,
                                  chatFontSize: chatFontSize, scheme: scheme)
        // The app's intro sits above the oldest message once there's nothing
        // older to load.
        let intro = appIntro.flatMap { model.ready && (model.exhausted || feed.isEmpty) ? $0 : nil }
        let introRows = intro.map {
            [FeedTableItem(id: Self.introRowID, key: IntroRowKey(text: $0, chatFontSize: chatFontSize, scheme: scheme))]
        } ?? []
        let offset = introRows.count
        let rows = introRows + items + [FeedTableItem(id: Self.typingRowID, key: typing)]
        return GeometryReader { g in
          FeedTableView(items: rows, controller: table, layoutWidth: stageWidth,
                        heightScope: (instance?.id ?? "") + "|" + threadID,
                        topInset: g.safeAreaInsets.top, bottomInset: g.safeAreaInsets.bottom,
                        isActive: isActive) { i in
            tableRow(i - offset, feed: feed, intro: intro)
                .environment(\.chatFontSize, chatFontSize)
                // A measuring host has no window to take the appearance from.
                .environment(\.colorScheme, scheme)
                .environment(\.mentionIndex, model.mentionIndex)
                .environment(\.messageMenuScope, menuScope)
                .environment(\.openURL, mentionOpenURL)
                .messageHoverTracker(tableHover)
          }
          .ignoresSafeArea()
        }
        // Your own send always lands you at the newest message (an arrival
        // from someone else only moves a following reader, which the table
        // does itself).
        .onChange(of: lastVisibleMessage?.viewID) { _, _ in
            if lastVisibleMessage?.mine == true { table.scrollToEnd() }
        }
        .onChange(of: model.ready) { _, _ in settleTable() }
        .onChange(of: table.isSettled) { _, _ in settleTable() }
        // What a refused ask for older history was waiting on.
        .onChange(of: isActive) { _, active in if active { table.nearTopAgain() } }
        .onAppear {
            if mountSpan == nil, !settled {
                mountSpan = Perf.begin("feed.mount", slowMs: 500)
            }
            let pane = pane
            table.onNearTop = { pane.isActive && loadOlderInTable() }
            // The row under the pointer → the hover tracker, keyed by server id
            // like MessageRowHover. A hidden pane hovers nothing (pane.
            // isActive follows isActive; this closure outlives the struct).
            let model = model, hover = tableHover
            table.onHoverRow = { viewID, window in
                guard pane.isActive else { return hover.pointerOverRow(nil, in: nil) }
                let id = viewID.flatMap { v in model.feedMessages.last { $0.viewID == v }?.id }
                hover.pointerOverRow(id, in: window)
            }
            settleTable()
            consumeThreadListRequest()
        }
        .background(appSignals)
        // Hidden until the table has stopped moving (FeedTableController.
        // isSettled) — the switcher keeps the outgoing chat on screen until
        // onSettled, so the switch reads as instant, never as a correction.
        .opacity(model.ready && table.isSettled ? 1 : 0)
        .overlay {
            if !model.ready { ProgressView().controlSize(.small) }
        }
        .overlay(alignment: .bottomTrailing) {
            if model.ready && table.isSettled && table.isFarFromEnd {
                Button {
                    table.scrollToEnd(animated: true)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.quaternary, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to latest")
                .help("Jump to latest")
                // Clear of an always-shown scroll bar, on the bubbles' edge.
                .padding(.trailing, 10 + (NSScroller.preferredScrollerStyle == .legacy
                    ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0))
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
    }

    private static let typingRowID = Int64.min
    private static let introRowID = Int64.min + 1
    private struct TypingRowKey: Equatable {
        let names: [String]
        let isGroup: Bool
        let themeName: String
        let chatFontSize: CGFloat
        let scheme: ColorScheme
    }
    private struct IntroRowKey: Equatable {
        let text: String
        let chatFontSize: CGFloat
        let scheme: ColorScheme
    }

    // Row `i` of the table: the app's intro (i < 0), a message, or (past the
    // last one) the typing row.
    @ViewBuilder
    private func tableRow(_ i: Int, feed: [ChatFeedModel.Message], intro: String?) -> some View {
        if i < 0 {
            // The app's start-of-history intro.
            Text(intro ?? "")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .padding(.vertical, 28)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
        } else if i < feed.count {
            let m = feed[i]
            let _ = Self.noteRowBody()
            row(m, previous: i > 0 ? feed[i - 1] : nil)
                // Optimistic send (web parity): the copy already shows
                // instantly and the confirm swaps it in place; once it's
                // gone slow (5s unconfirmed) the bubble dims, with a
                // VoiceOver cue so the delay isn't conveyed by opacity
                // alone.
                .opacity(m.pending && m.slow ? 0.55 : 1)
                .accessibilityHint(m.pending ? (m.slow ? "Still sending" : "Sending") : "")
        } else if !model.typing.isEmpty {
            // The web's typing bubble: three bouncing dots, them-side.
            HStack(spacing: 0) {
                TypingBubble(theme: theme,
                             label: isGroup ? typingSummary(model.typing) : nil)
                Spacer(minLength: 48)
            }
            .padding(EdgeInsets(top: 8, leading: 12, bottom: 2, trailing: 12))
        } else {
            Color.clear.frame(height: 0).accessibilityHidden(true)
        }
    }

    // FeedRowKey plus what a row reads from the environment — a table cell
    // only changes when its key does.
    private struct TableRowKey: Equatable {
        let row: FeedRowKey
        let chatFontSize: CGFloat
        let scheme: ColorScheme
    }
    private struct TableRowGlobals: Equatable {
        let chatFontSize: CGFloat
        let scheme: ColorScheme
        let stageWidth: CGFloat
        let themeName: String
        let isGroup: Bool
        let replyTypes: GroupReplyTypes
        let downloadID: String?
        let downloadProgress: Double?
        let danceID: Int64?
        let danceTick: Int
        let roster: [RosterEntry]
        let rowInputs: Int
    }

    // The table lands at the newest row by itself, so "settled" (the
    // switcher's cue to drop the outgoing feed) is simply "ready".
    private func settleTable() {
        guard !settled, model.ready, table.isSettled else { return }
        settled = true
        onSettled?()
        consumeJump()
        table.nearTopAgain()
        if let span = mountSpan {
            mountSpan = nil
            let count = model.messages.count
            DispatchQueue.main.async { span.end("\(count) messages") }
        }
    }

    // The reader reached the oldest loaded rows: page one back. The table
    // keeps their row where it was as the page lands at the top.
    private func loadOlderInTable() -> Bool {
        guard settled, model.ready, !model.exhausted, !tableLoadingOlder else { return false }
        tableLoadingOlder = true
        let loaded = model.messages.count
        Task {
            await model.loadOlder()
            tableLoadingOlder = false
            // A page landed. If the reader is still at the top (it added no
            // feed rows, or too few to scroll away), no edge will fire again.
            // A load that brought nothing isn't retried: that would be a loop.
            if model.messages.count > loaded { table.nearTopAgain() }
        }
        return true
    }

    // The feed column — the transcript, the channel composer inset and the
    // top integrity banner — split out of body so the docked thread pane can
    // sit BESIDE it (spec §6).
    private var feedAndComposer: some View {
        tableTranscript
        // The thread view lifts over the FEED pane only (the web's
        // .chatapp-feedwrap overlay) — applied before the composer inset, so
        // the real composer below stays live, staged to the thread's root.
        // Kept as the !threadDocked path only: Mac v1 always docks (§6).
        .overlay {
            if let rootID = threadRootID, !threadDocked {
                threadOverlay(rootID)
                    .environment(\.messageMenuScope, threadMenuScope)
                    .transition(.opacity.combined(with: .offset(y: 12)))
            }
        }
        // spacing 0: the default safe-area spacing left a visible dead strip
        // between the scrollbar's end (and the jump button's gap) and the
        // composer's top edge.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // An ended DM (#578): the server refuses new messages, so the
            // composer gives way to the closed banner — the one honest action
            // left is Reopen.
            if model.dmClosed {
                dmClosedBanner
            } else {
                // The material band lives on the input row INSIDE `composer`,
                // never on this whole inset: staged previews/banners float
                // transparent above it, so the band can't grow and curtain the
                // chat (the failure that got the original full-inset .bar slab
                // removed).
                composer
            }
        }
        // The feed's inline status line — in flow above the transcript, never
        // floating (see FeedNoteBar). Nothing to say renders nothing.
        .safeAreaInset(edge: .top, spacing: 0) {
            FeedNoteBar(feedNote)
        }
        // Tamper-evidence failure banner (docs/tamper-evidence.md) — only when
        // this space fails an integrity check; "What's this?" fills the report
        // alert below.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let instance {
                IntegrityBanner(monitor: NativeFeedModelCache.shared.integrityMonitor(for: instance)) {
                    integrityReport = NativeFeedModelCache.shared
                        .integrityMonitor(for: instance).reportLines().joined(separator: "\n")
                }
            }
        }
    }

    // Register this feed as its pane's drop receiver for as long as it is
    // mounted — visibility is the drop surface's problem, not ours. A
    // default-command thread (text-only surface) or an instance-less mount
    // (the Debug diff pane) registers nothing, so the drag shows no + badge
    // there — same behaviour the per-feed type-list gate used to give.
    private func registerForDrops() {
        guard defaultCommand == nil, let key = instance?.origin else { return }
        // Registered once per mount, so the target is decided AT DROP TIME
        // from live state (the closure's @State reads go through SwiftUI's
        // storage, not a snapshot): the window zone pre-empts the fields'
        // own onStageDrop backstops, so this closure is what decides which
        // composer a dropped file lands on.
        PaneDropRouter.shared.register(app.paneKey(key), token: dropToken) { pb, point in
            let target = dropTarget(at: point)
            guard stageDrop(pb, into: target) else { return }
            // The caret follows the file into the bar it landed on — the same
            // move pickFiles makes for the "+" picker, and what keeps Return
            // meaning "send this" straight after a drop. Not while the
            // Threads list stands, though: it OWNS the caret while it's up
            // (openThreadList), and a column you can't Escape out of is a trap.
            guard !showThreadList else { return }
            switch target {
            case .main: composerFocused = true
            case .pane: paneFocused = true
            }
        }
    }

    // WHERE you dropped decides which composer stages the file — never which
    // composer holds the caret. Routing by focus (this closure's first cut)
    // meant that with a thread open EVERY drop in the window went to the
    // pane, because opening a thread claims the caret: dropping a photo on
    // the channel composer put it in the thread (James, Mac, 2026-08-30).
    //
    // COORDINATE SPACES: `point` and `threadPaneFrame.rect` are both SwiftUI
    // `.global` — top-left origin, measured from the window's content view.
    // The drop surface does the one AppKit flip (RootView's DropCatcherView /
    // PaneDropDelegate); LiveFrame answers in that space by construction.
    // Nothing is converted here, and nothing here may assume otherwise.
    private func dropTarget(at point: CGPoint) -> ComposerTarget {
        // No docked pane on screen → the channel composer, exactly as before.
        // The Threads list borrows the SAME column and covers the pane
        // opaquely, so while it stands the pane's composer can't be seen: a
        // drop over it belongs to the bar the reader can actually look at.
        let paneShowing = threadDocked && threadRootID != nil && !showThreadList
        let rect = paneShowing ? threadPaneFrame.rect : .zero
        let target: ComposerTarget = rect.contains(point) ? .pane : .main
        // The whole diagnosis of a future "it went to the wrong box", from
        // `log show` alone: the point, the pane it was tested against, and
        // where it ended up.
        Logger.identity.info("""
            drop router: at \(PaneDropRouter.pt(point), privacy: .public) \
            pane \(PaneDropRouter.rc(rect), privacy: .public) \
            → \(target == .pane ? "pane" : "main", privacy: .public)
            """)
        return target
    }

    // ---- per-thread scroll memory -------------------------------------------
    // Where the reader was (a row and how far down the viewport its top sat),
    // stored in the app state so it outlives this view's per-thread teardown.
    // Nil = at the newest message (being at the bottom IS the no-anchor
    // state). The table keeps the reading current itself (readingAnchor); it
    // is saved when the feed goes and read back by init.

    private func storeAnchor(_ anchor: NativeFeedModelCache.FeedScrollAnchor?) {
        guard let iid = instance?.id else { return }
        app.feedScrollAnchors[iid + "|" + threadID] = anchor
        // 🤖 A saved anchor is a row this window will scroll back to, so it
        // holds the model's history against trimming for exactly as long as
        // it exists (every anchor write funnels through here). Keyed by
        // window: the model is shared, the anchor is per window.
        model.setTrimHold("anchor|" + app.windowID, anchor != nil)
    }

    private var mountTrimHoldKey: String { "mount|" + dropToken.uuidString }

    // 🤖 Save the table's reading position — by server id, so a reload still
    // finds the row.
    private func captureAnchor() {
        guard instance != nil, table.isSettled else { return }
        guard let a = table.readingAnchor else { return storeAnchor(nil) }
        let id = model.feedMessages.last { $0.viewID == a.id }?.id ?? a.id
        storeAnchor(.init(rowID: id, fraction: a.fraction))
    }

    // The feed stays invisible until the table has landed (settleTable) —
    // the reader finds the chat already in place, never watches it move.
    @State private var settled: Bool
    // The open's "click → usable feed" measurement, the iOS feed.mount twin:
    // begun at the opening appear, ended one turn after `settled` commits so
    // the reveal frame's layout is inside it. Same span name — the ledger
    // report digests both platforms through one seam.
    @State private var mountSpan: Perf.Span?
    #if DEBUG
    // 🤖 The perf gates' counters (FeedPerfGateTests, docs/performance.md):
    // what a trigger made the feed DO, counted rather than timed, so a gate
    // reads the same on any machine. feedPasses = the transcript's row list
    // was rebuilt (the feed's body re-ran); rowBodies = a message row was
    // built for a table cell (to measure or to draw); gatherFilters = the
    // gather theme re-filtered the whole fold (visibleFeedMessages).
    nonisolated(unsafe) static var _testFeedPasses = 0
    nonisolated(unsafe) static var _testRowBodies = 0
    nonisolated(unsafe) static var _testGatherFilters = 0
    #endif
    private static func noteFeedPass() {
        #if DEBUG
        _testFeedPasses &+= 1
        #endif
    }
    private static func noteRowBody() {
        #if DEBUG
        _testRowBodies &+= 1
        #endif
    }
    private static func noteGatherFilter() {
        #if DEBUG
        _testGatherFilters &+= 1
        #endif
    }

    // Bubble row with run-grouping, mirroring the web feed: the sender name
    // shows once per run (groups only), and bubbles inside a run sit tighter
    // than bubbles that start one.
    // One Equatable key per feed row — what the row DRAWS. SwiftUI can't
    // prove a row unchanged on its own (each pass hands MessageBubble ~nine
    // fresh closures), so the table compares this key instead: an unchanged
    // key keeps the cell, its height and its host (issue #1071, the "hangs
    // when I load in" bug, is why rows are keyed at all).
    // ⚠️ Every render input must be listed — a field missing from the key
    // means its changes stop repainting rows.
    private struct FeedRowKey: Equatable {
        let message: ChatFeedModel.Message
        let previous: ChatFeedModel.Message?  // grouping: separator + same-sender run
        let mutedFold: Bool
        let senderName: String
        let senderAvatar: AvatarSource?
        let replyTypes: GroupReplyTypes
        let canEdit: Bool                     // messageActions' one state read
        let isGroup: Bool
        let themeName: String
        let stageWidth: CGFloat
        // 🤖 Per-row slices of feed-global state: only the row that owns the
        // downloading attachment carries its id + progress, and only the dance
        // target carries its tick; every other row holds nil. Keying on the
        // globals would re-render EVERY built row on each progress tick, and
        // leaving the dance out would stop the jump wave firing on a row that
        // is already built (the wave reads danceID/danceTick in the body).
        let downloadingID: String?
        let downloadingProgress: Double?
        let danceTick: Int?
    }

    private func rowKey(_ m: ChatFeedModel.Message,
                        previous: ChatFeedModel.Message?) -> FeedRowKey {
        // The download is keyed by ATTACHMENT id (MessageBubble matches it per
        // attachment), so "is it mine" is whether this message carries it.
        let ownsDownload = videoDownload.map { d in
            m.attachments.contains { $0.id == d.id }
        } ?? false
        return FeedRowKey(message: m, previous: previous,
                          mutedFold: model.foldsAsMuted(m),
                          senderName: model.senderName(m),
                          senderAvatar: m.raw.uid.flatMap(mentionAvatar),
                          replyTypes: thread.allowedReplyTypes,
                          canEdit: model.canEdit(m),
                          isGroup: isGroup, themeName: themeName,
                          stageWidth: stageWidth,
                          downloadingID: ownsDownload ? videoDownload?.id : nil,
                          downloadingProgress: ownsDownload ? videoDownload?.progress : nil,
                          danceTick: m.id == danceID ? danceTick : nil)
    }

    @ViewBuilder
    private func row(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?) -> some View {
        if m.action {
            // A /me-style app action line — centred, muted, no bubble
            // (style.css .chatapp-action).
            Text(m.text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
                .modifier(MessageRowHover(enabled: themeName == "gather", id: m.id))
        } else if model.foldsAsMuted(m) {
            mutedRow(m, previous: previous)
        } else {
            bubbleRow(m, previous: previous)
        }
    }

    // A muted member's message (#578): the quiet stub, revealed per-message
    // for the session. Keeps the run/separator grouping so revealing it never
    // reshuffles the feed around it. Always a "them" row — own messages and
    // uid-less legacy ones never fold (foldsAsMuted).
    @ViewBuilder
    private func mutedRow(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?) -> some View {
        let separator = timeSeparator(at: m.at, previous: previous?.at)
        let startsRun = separator != nil || !ChatFeedModel.sameSender(previous, m)
        if let separator {
            separatorRow(separator, at: m.at)
        }
        HStack(spacing: 0) {
            MutedMessageStub { model.revealMuted(m.id) }
            Spacer(minLength: 48)
        }
        .padding(EdgeInsets(top: themeName == "gather" && separator != nil ? 2 : (startsRun ? 8 : 2),
                            leading: 14, bottom: 2, trailing: 10))
        .modifier(MessageRowHover(enabled: themeName == "gather", id: m.id))
    }

    // The dated/time-only run separator — one builder for bubble and muted rows.
    private func separatorRow(_ separator: TimeSeparator, at: Int64) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if themeName == "gather" {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                    .frame(maxWidth: .infinity)
            }
            HStack(alignment: .center, spacing: 4) {
                if separator == .dated {
                    Text(chatDayLabel(at)).fontWeight(.semibold)
                }
                Text(chatTime(at))
            }
            .fixedSize()
            if themeName == "gather" {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                    .frame(maxWidth: .infinity)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, themeName == "gather" ? 14 : 0)
        // Balance the visible gap to the preceding text and the next sender
        // row; equal inset values leave the lower gap looking larger.
        .padding(.top, themeName == "gather" ? 12 : 14)
        .padding(.bottom, themeName == "gather" ? 6 : 4)
    }

    @ViewBuilder
    private func bubbleRow(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?) -> some View {
        // The web's exact grouping (chat.js viewItems): a dated separator when
        // the feed opens or the day changes, time-only past a 15-minute gap;
        // a same-sender run only continues when no separator intervenes.
        let separator = timeSeparator(at: m.at, previous: previous?.at)
        let startsRun = separator != nil || !ChatFeedModel.sameSender(previous, m)
        if let separator {
            separatorRow(separator, at: m.at)
        }
        HStack(spacing: 0) {
            if m.mine && !theme.transcript { Spacer(minLength: 0) }
            MessageBubble(message: m, showSender: (isGroup || theme.transcript) && startsRun,
                          senderName: model.senderName(m),
                   senderAvatar: m.raw.uid.flatMap(mentionAvatar),
                          onAvatarTap: { source, image, frame in
                              openSenderAvatar(source, image: image, frame: frame, name: model.senderName(m))
                          },
                          theme: theme,
                          onJump: { target in jump(to: target) },
                          onOpenThread: { root in openThread(root) },
                          blobSource: { att in model.blobSource(att) },
                          onImageTap: { att, image, frame in
                              app.lightbox = LightboxItem(id: att.id, name: att.name,
                                                          image: image, sourceFrame: frame)
                              upgradeLightbox(att, frame: frame)
                          },
                          onFileTap: { att in download(att) },
                          onVideoTap: { att, frame in playVideo(att, from: frame) },
                          downloading: videoDownload,
                          actions: messageActions(m, times: true),
                          dragItem: { att in
                              guard att.isImage || att.isVideo else { return nil }
                              return AttachmentDragItem(filename: att.name ?? (att.isImage ? "photo.jpg" : "video.mp4"),
                                                        mimeType: att.type, isImage: att.isImage,
                                                        fetch: { await model.blobData(att) })
                          },
                          // A card that loads later grows its row, which
                          // reports its new height to the table itself.
                          unfurl: { url in await model.unfurl(url) },
                          // 🤖 A resolved card renders synchronously, so the
                          // table's off-screen measure (where .task never
                          // runs) includes it.
                          peekUnfurl: { model.cachedUnfurl($0) },
                          onYouTube: { videoID, start, frame in
                              app.youtubeLightbox = YouTubeLightboxItem(videoID: videoID, start: start,
                                                                        sourceFrame: frame)
                          })
                // 🤖 The times' gutter is always reserved, so showing them never
                // re-wraps a bubble or covers one: yours slide into the space,
                // everyone else's already leave it clear (Paul, 2026-11-05; the
                // iOS feed's shape). A transcript theme prints each message's
                // time inline, so it has no gutter and needs no room for one.
                .frame(width: max(0, stageWidth - (theme.transcript ? 0 : Self.timeGutter)),
                       alignment: m.mine && !theme.transcript ? .trailing : .leading)
            if !m.mine || theme.transcript { Spacer(minLength: 0) }
        }
        .modifier(TimesGutter(enabled: !theme.transcript, gutter: Self.timeGutter,
                              shifts: m.mine, time: chatTime(m.at)))
        // Keep Gather's separator spacing and the header's 14pt side insets.
        .padding(EdgeInsets(top: themeName == "gather" && separator != nil ? 2 : (startsRun ? 8 : 2),
                            leading: 14, bottom: 2, trailing: 14))
        .jumpWave(on: m.id == danceID, tick: danceTick)
        .modifier(MessageRowHover(enabled: themeName == "gather", id: m.id,
                                  actions: messageActions(m, times: true)))
    }

    // The list ⌘R / ⌘T read — see the tick handlers above. The feed's
    // VISIBLE list when no thread is open: a thread-only reply is never the
    // "latest message" in front of the reader.
    private var hotkeyMessages: [ChatFeedModel.Message] {
        guard let rootID = threadRootID else { return visibleFeedMessages }
        return ChatFeedModel.threadItems(in: model.messages, root: rootID)
    }

    // The ended-DM banner that takes the composer's place (#578): inline in
    // the composer's layout slot — never floating over the feed. A refused
    // reopen swaps the line for its reason (their DM door / a blip), the
    // web's dm-closed-bar behaviour.
    @State private var reopenBusy = false
    @State private var reopenNote: String?

    private var dmClosedBanner: some View {
        HStack(spacing: 10) {
            Text(reopenNote ?? "This conversation is closed.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reopen") {
                guard let onReopenDM else { return }
                reopenNote = nil
                reopenBusy = true
                Task {
                    switch await onReopenDM() {
                    case .ok:
                        break // the flag flips (store + model); the composer returns
                    case .dmsClosed:
                        reopenNote = "They're not accepting direct messages right now."
                    case .failed:
                        reopenNote = "Couldn't reopen — try again."
                    }
                    reopenBusy = false
                }
            }
            .disabled(reopenBusy || onReopenDM == nil)
            .accessibilityHint("Reopens this conversation for both of you")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(FrostedBand())
    }

    // The native composer — the first native SEND path: the message is
    // encrypted in Swift (ChatFeedModel.send) and framed straight onto the
    // native WebSocket. Return sends (desktop shouldSend), ⌥Return newlines.
    // The bar itself is MessageComposerBar (file scope, below) — one
    // instantiable view, so the docked thread pane can mount a second one
    // with its own draft. This is the MAIN mount: user-armed reply/edit
    // banners (fixedReply nil), commands on, the command-host panel in the
    // slot, and the send/staging/host machinery below supplied as closures.
    private var composer: some View {
        MessageComposerBar(
            model: model,
            theme: theme,
            fixedReply: nil,
            allowCommands: true,
            placeholder: defaultCommand?.placeholder ?? "Message",
            // The bar's isActive is its may-claim-first-responder gate; with
            // the docked thread pane open, the caret belongs to the PANE's
            // bar, so the channel bar stands down (closeThread hands focus
            // back explicitly). Regaining the APP is the exception: the caret
            // comes back HERE even with a thread open, so this bar owns
            // focusOnActivate whenever its space is the one on screen.
            isActive: isActive && !(threadDocked && threadRootID != nil),
            focusOnActivate: isActive,
            settled: settled,
            formatAsYouType: formatAsYouType,
            roster: roster,
            myUserId: myUserId,
            hasBot: hasBot,
            appCommands: appCommands,
            hostRows: hostRows,
            mentionAvatar: mentionAvatar,
            draft: $draft,
            composerFocused: $composerFocused,
            controller: composerController,
            staged: staged,
            sendQueued: sendQueued,
            replyTo: replyTo,
            editingID: editingID,
            routeNotice: routeNotice,
            busyText: busyText,
            onSend: sendDraft,
            // The "+" and paste/drop staging are gone in a default-command
            // thread (To-do) — text-only surface, matching the web and iOS.
            onPickFiles: defaultCommand == nil ? { pickFiles(into: .main) } : nil,
            onUnstage: { s in
                staged.removeAll { $0.id == s.id }
                fireQueuedSend() // cancels or releases a queued send
            },
            onCancelReply: cancelReply,
            onCancelEdit: cancelEdit,
            onDraftChanged: { text in
                // The typing beats: alive while there's a draft, an immediate
                // clear when it empties (edits don't announce themselves).
                model.typingBeat(active: !text.isEmpty && editingID == nil)
                // A "/" draft pre-warms the command host, so the page has booted
                // by the time Enter runs the command (a cold page queues it).
                if text.first == "/", commandHost == nil { ensureCommandHost() }
                // External sets too (cleared after a send forgets the draft).
                parkDraft(text, rich: composerController.view?.textStorage)
            },
            onEscapeFallback: {
                // An open command panel is the most recently summoned layer —
                // Escape peels it (after the bar's own typeahead) before
                // reply/edit below (the page posts {panel: null} back, which
                // collapses the frame, so the panel's onClose hook always runs).
                if panelVisible {
                    commandHost?.dismissPanel()
                    return true
                }
                // This bar's OWN armed layer next — exactly what its banner
                // ✕ does. Handled here as well as by the ✕'s cancelAction so
                // the result doesn't hinge on AppKit's key-equivalent-vs-
                // keyDown order (whichever fires first consumes the key).
                if editingID != nil {
                    cancelEdit()
                    return true
                }
                if replyTo != nil {
                    cancelReply()
                    return true
                }
                // Nothing armed: a no-op, as before. The channel bar never
                // closes the docked pane — that's the pane bar's Escape, or
                // its ✕ — so a reflex Escape here can't take the thread away.
                return false
            },
            ownsCancelKey: !paneFocused,
            onEditLatest: {
                // ↑ edits the latest own message IN THE FEED — a thread
                // reply of mine is edited from the pane (its own ↑).
                guard let last = model.feedMessages.last(where: { $0.mine && !$0.action && shows($0) })
                else { return false }
                startEdit(last)
                return true
            },
            // Paste an image (or a copied file) straight onto the draft — it
            // stages as an upload, like the web composer's paste; a file DRAG
            // landing on the field stages too. Absent in a default-command
            // thread (text-only surface), so a text paste stays a plain paste.
            onStagePaste: defaultCommand == nil ? { stagePasteboard($0) } : nil,
            onStageDrop: defaultCommand == nil ? { stageDrop($0) } : nil,
            panel: commandPanel
        )
    }

    // A command's results panel (the command-host webview — the page draws its
    // own header + ✕): in-flow above the composer's banners (the bar's panel
    // slot), occupying layout like the web's .cmd-panel, sized by the page's
    // measure. Mounted PERMANENTLY at height 0 once the host exists, for three
    // reasons: revealing by height (not insertion) animates as a real ease-up
    // instead of SwiftUI's insertion fade; the page always has the pane's true
    // width, so its height measure is right the first time (no post-reveal
    // jump); and an attached webview keeps its rendering callbacks live.
    @ViewBuilder private var commandPanel: some View {
        if let host = commandHost {
            // The command-host page suppresses its own border/shadow (the
            // webview is edge-to-edge there) — this frame is the panel's
            // chrome: a hairline and a subtle lift, matching the web's
            // .cmd-panel. Both fade with visibility so the parked 0-height
            // frame leaves no ghost line above the composer.
            CommandPanelWebView(host: host)
                .frame(height: panelVisible ? panelHeight : 0)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.primary.opacity(panelVisible ? 0.08 : 0), lineWidth: 1)
                )
                .shadow(color: .black.opacity(panelVisible ? 0.10 : 0), radius: 7, y: 2)
                .padding(.horizontal, 8)
                .allowsHitTesting(panelVisible)
                .accessibilityHidden(!panelVisible)
        }
    }

    private var hasContent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !staged.isEmpty
    }

    private var uploadsInFlight: Bool {
        staged.contains { $0.attachment == nil }
    }

    // Show (or clear, with nil) the default-command push-back. Every showing
    // bumps the generation, so an in-flight clear timer from an EARLIER
    // showing — even of the identical string — can never wipe this one early.
    private func setRouteNotice(_ text: String?) {
        routeNoticeGen += 1
        routeNotice = text
        guard text != nil else { return }
        let gen = routeNoticeGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            if routeNoticeGen == gen { routeNotice = nil }
        }
    }

    // The thread's command host, created on first use (and pre-warmed the
    // moment a draft turns into a "/" — see onChange(of: draft)). Re-points
    // `sink` at THIS mount every call, like the model-cache re-point pattern,
    // so a revisited thread's cached host talks to the pane on screen.
    // The app-host projection queries (docs/native-apps.md phase 5): the
    // model asks the thread's command host to project app events it has no
    // built-in projection for. Lazy — the host webview only spins up when a
    // thread actually contains such an event (or a command is typed).
    private func installProjector() {
        guard let instance else { return }
        let thread = thread, myUserId = myUserId, ikB64 = instanceKeyB64
        model.projector = { eventJSON, group in
            let host = CommandHostCache.shared.host(for: instance, thread: thread,
                                                    myUserId: myUserId, instanceKeyB64: ikB64)
            return await host.projectEvent(eventJSON, group: group)
        }
    }

    @discardableResult // the "/" pre-warm wants the side effect, not the host
    private func ensureCommandHost() -> CommandHost? {
        guard let instance else { return nil }
        let host = commandHost ?? CommandHostCache.shared.host(
            for: instance, thread: thread, myUserId: myUserId, instanceKeyB64: instanceKeyB64)
        if commandHost == nil { commandHost = host }
        host.sink = { event in
            switch event {
            case .panel(_, let height, let animate): // the web panel draws its own header
                // The app's call (spec.animate): ease the reveal, or appear
                // instantly. The web panel skips its in-page ease in command-
                // host mode, so this is the ONE animation either way.
                panelAnimates = animate
                withAnimation(animate ? .easeOut(duration: 0.22) : nil) {
                    panelHeight = min(height, 340)
                    panelVisible = true
                }
            case .panelClosed:
                withAnimation(panelAnimates ? .easeIn(duration: 0.2) : nil) {
                    panelVisible = false
                }
            case .panelHeight(let h):
                // Late re-measures (fonts, images) ease too — an abrupt snap
                // here read as a "jump" after the reveal.
                if panelVisible {
                    withAnimation(panelAnimates ? .easeInOut(duration: 0.18) : nil) {
                        panelHeight = min(h, 340)
                    }
                }
            case .composerInsert(let text):
                // A panel acting on the composer (an /emoji tap) — inserted at
                // the caret, like the web's insertAtCaret.
                composerController.insert(emojiOnlyCount(text) > 0 ? EmojiSkinTone.preferred.applying(to: text) : text, replacingUTF16: nil)
                composerFocused = true
            case .notice(let from, let text):
                // A command's private "only visible to you" reply — the same
                // inline slot the default-command push-back uses.
                setRouteNotice(from.isEmpty ? text : "\(from) — \(text)")
            case .commands(let rows):
                // The thread's live command catalogue landed — the forwarding
                // decision follows it from here, and the composer bar re-ranks
                // its typeahead on the rows change (onChange(of: hostRows)).
                hostRows = rows
            }
        }
        // Cross-thread command routing (docs/native-apps.md phase 3): the page
        // asks for one narrow thread key ({needKey}) or an app's personal
        // thread ({needAppThread}); answer from what THIS member already
        // holds — never the private key.
        let origin = instance.origin
        host.keyProvider = { tid in
            guard let e = SharedThreadKeys.lookup(threadID: tid), e.origin == origin else { return nil }
            return e.key.base64urlEncodedString()
        }
        host.appThreadProvider = { [weak store] app, title in
            guard let store, let id = await store.openOrCreateAppThread(app: app, title: title)
            else { return nil }
            if let key = store.threads.first(where: { $0.id == id })?.threadKeyB64, !key.isEmpty {
                return (id, key)
            }
            return nil
        }
        if !host.commandRows.isEmpty, hostRows.isEmpty { hostRows = host.commandRows }
        return host
    }

    // The wire form of the draft: serialized markdown when the field is
    // mounted (styled runs become markers — the vector-pinned twin), the raw
    // draft otherwise. Commands and routing always read `draft` (the display
    // text), mirroring the web's plain/markdown split.
    private var wireDraft: String {
        // Opted out of format-as-you-type = typed markers are literal and
        // must render literally: escape them; only the WYSIWYG formats.
        let wire = composerController.serializedMarkdown(escapeLiterals: !formatAsYouType)
        return wire.isEmpty ? draft : wire
    }

    private func sendDraft() {
        // An edit replaces the message in place — no attachments/reply staging.
        // cancelEdit (not inline clears) so an edit inside an open thread view
        // hands the composer back to the thread's staged reply.
        if let id = editingID {
            if model.edit(id, text: wireDraft) { cancelEdit() }
            return
        }
        if let replyTo, !(replyTo.thread == true ? thread.allowedReplyTypes.allowsThread : thread.allowedReplyTypes.allowsQuote) {
            showFeedNote("This reply type is no longer enabled for this group.")
            return
        }
        guard hasContent else { return }
        // Slash commands (only a bare text command — attachments/reply stage a
        // normal message). /me broadcasts an action line, /theme applies a
        // theme, everything else falls through to a normal send so a bot
        // answers it (matching the web).
        if staged.isEmpty, replyTo == nil, draft.first == "/" {
            switch SlashCommand.parse(draft, meName: model.myScreenName) {
            case .me(let line):
                if model.sendAction(line) { draft = "" }
                return
            case .setTheme(let id):
                themeName = id
                draft = ""
                return
            case .openThemes:
                draft = ""
                openThemeSettings()
                return
            case .integrity:
                draft = ""
                integrityReport = (model.integrity?.reportLines()).map { $0.joined(separator: "\n") }
                    ?? "Integrity monitoring isn't active for this space."
                return
            case .help, .sendAsMessage:
                // Not the native floor. The current app-thread's own verbs
                // stay native (the default-command block below); everything
                // else consults the thread's commandItems() rows: a
                // bot-answered command rides to the conversation as a
                // message, and every framework-owned command — /emoji, /gif,
                // /todo, a custom app's verb, even a typo (the web engine
                // answers "Unknown command — try /help" as a private notice
                // instead of posting the literal) — forwards to the command
                // host. Cleared immediately, like the web composer —
                // runCommand consumes a command attempt synchronously (a
                // booting page queues it).
                let ownVerb = defaultCommand.map {
                    AppDefaultCommand.routing(draft, spec: $0) != .passthrough
                } ?? false
                if !ownVerb, let host = ensureCommandHost(),
                   CommandRouting.route(draft, rows: hostRows.isEmpty ? host.commandRows : hostRows) == .host {
                    cmdLog.notice("forwarding to the command host: \(draft, privacy: .public)")
                    host.run(draft)
                    draft = "" // onChange(of: draft) ends the typing beat
                    return
                }
                break // fall through — a bot answers /help and bot commands
            }
        }
        // Default-command thread (To-do, Reminders): plain text — or one of the
        // app's own verbs — becomes the app event instead of a chat message
        // nobody reads; a bare verb is consumed, never posted. Async because
        // Reminders schedules server-side first; the sync routing() pre-check
        // decides whether the draft is ours at all (passthrough → normal send).
        // The routing contract is shared with iOS via routeDefaultCommand.
        if staged.isEmpty, replyTo == nil, let dc = defaultCommand,
           AppDefaultCommand.routing(draft, spec: dc) != .passthrough {
            // One routing in flight at a time: the draft deliberately stays
            // visible during the schedule round-trip, so a second Enter must
            // not double-create the reminder.
            guard !dcRouting else { return }
            dcRouting = true
            let text = draft
            Task { @MainActor in
                defer { dcRouting = false }
                switch await model.routeDefaultCommand(text, spec: dc) {
                case .sent:
                    // Clear only what we sent — typing during the schedule
                    // round-trip must never be wiped by a stale completion.
                    if draft == text { draft = "" }
                    setRouteNotice(nil) // a success retires any stale push-back
                case .rejected(let prompt):
                    // The app pushing back ("when should I remind you?") — the
                    // draft stays put to fix; this line is the instruction.
                    setRouteNotice(prompt)
                case .kept, .notHandled:
                    break // draft stays put (down socket)
                }
            }
            return
        }
        // Mid-upload, the send queues instead of blocking (web PR #269): the
        // button spins and fireQueuedSend releases it when the batch resolves.
        guard !uploadsInFlight else {
            sendQueued = true
            return
        }
        // Only clear once the send reaches the socket — a down socket keeps the
        // draft to resend, never silently drops it (the web's rule).
        if model.send(wireDraft, attachments: staged.compactMap(\.attachment), replyTo: replyTo) {
            draft = ""
            staged = []
            // Overlay model only: sending from an open thread view keeps it
            // open and re-stages the reply to its root, like iMessage (web
            // parity). Docked, the channel bar stays on the channel — the
            // pane's own composer carries the thread (sendPaneDraft).
            if threadRootID != nil, !threadDocked { stageThreadReply() } else { replyTo = nil }
            sendQueued = false
        }
    }

    // /themes (or a bare/unknown /theme) opens the Settings window, where the
    // theme picker lives — the native equivalent of the web's picker sheet.
    private func openThemeSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if NSApp.responds(to: Selector(("showSettingsWindow:"))) {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        } else {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    // ---- the Threads list (chat.js paintThreadList / the ▤ Threads row) -----

    // This chat's threads as a right-hand column — the same responsive dock the
    // thread pane uses, with the same chrome, because it is the same slot.
    // Rows open a thread, which swaps this column for that thread's pane.
    private var threadListPane: some View {
        // openThread drops the list itself (one dock), so the column swaps in
        // one update rather than sliding out and back in.
        ReplyThreadListView(model: model, theme: theme,
                            onOpen: { root in openThread(root) },
                            onClose: closeThreadList)
            .frame(minWidth: 0, maxWidth: .infinity)
            .background(theme.panel.resolved(scheme))
            // The list OWNS the focus while it's up (openThreadList claims it),
            // so Escape lands here rather than on the composer it covered —
            // whose own Escape means "cancel the reply", not "close this".
            // Never destructive: unlike a composer, an index holds nothing you
            // could lose, so it needs no draft guard.
            .focusable()
            .focused($threadListFocused)
            // …but it is not a tab stop, so it draws no ring: an index is not
            // a control, and macOS would outline the whole 340pt column. The
            // rows inside are real buttons and keep their own focus rings, so
            // keyboard focus stays visible where it means something.
            .focusEffectDisabled()
            .onExitCommand { closeThreadList() }
            // A complementary landmark beside the feed, never a modal — the
            // same standing the thread pane has.
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Threads")
    }

    // The list borrows the dock from whatever is in it (see the body) — an
    // open thread is left alone, composer and all, and comes back when the
    // list closes. It does take the CARET, though: a column you can't dismiss
    // from the keyboard is a trap, and the covered composer must not keep
    // first responder under it.
    private func openThreadList() {
        withAnimation(.easeOut(duration: 0.18)) { showThreadList = true }
        guard isActive else { return }
        paneFocused = false
        composerFocused = false
        threadListFocused = true
    }

    private func closeThreadList() {
        guard showThreadList else { return }
        withAnimation(.easeOut(duration: 0.15)) { showThreadList = false }
        // Closing a column must never leave the caret nowhere. Handing the
        // dock back to a thread that was already open puts it in that pane's
        // composer, where the reader left it; otherwise it goes to the channel
        // bar. Both gated on the pane actually being on screen — every visited
        // space stays mounted, and a parked one must never steal first
        // responder from the visible space.
        guard isActive else { return }
        if threadRootID != nil, threadDocked {
            paneFocused = true
        } else {
            composerFocused = true
        }
    }

    // The header kebab's Threads row, arriving over MacAppState (the header is
    // painted a view up). Consumed once, like a search hit's jump — and only
    // by the feed the request names, since every visited space stays mounted.
    //
    // Also drained on appear, for the same reason consumeJump is: the header
    // is drawn in states where this feed isn't mounted at all (a group in
    // Interface mode, an app thread's pane), so a click there waits here and
    // opens the list when the conversation comes back — rather than being
    // silently dropped.
    private func consumeThreadListRequest() {
        guard isActive, app.nativeReplyThreadList?.thread == threadID else { return }
        app.nativeReplyThreadList = nil
        openThreadList()
    }

    // ---- reply-thread view (chat.js openThread/closeThread/stageThreadReply) --

    // The lifted thread panel over the dimmed feed pane. Rows reuse the exact
    // MessageBubble wiring the feed uses (right-click menu, lightboxes,
    // drag-out), so everything keeps working inside the view; reply actions in
    // here resolve to the thread's ROOT via the same startReply path. Escape
    // closes it through the reply banner's ✕ (.cancelAction → cancelReply).
    private func threadOverlay(_ rootID: Int64) -> some View {
        ReplyThreadView(model: model, rootID: rootID, isGroup: isGroup, transcript: theme.transcript,
                        jumpTarget: threadJump, jumpTick: threadJumpTick,
                        onClose: closeThread,
                        onRootPaged: {
                            // The root just paged in — refresh the banner to its
                            // live snapshot, unless an edit borrowed the composer.
                            if editingID == nil, replyTo?.id == rootID { stageThreadReply() }
                        },
                        row: { m, showSender in threadBubble(m, showSender: showSender) })
    }

    // The DOCKED thread pane (spec §6): ReplyThreadView's panel content —
    // header/✕, paging note, the root and its replies as one list — as a
    // flush right-hand column with its OWN composer at the bottom, the web's
    // .chatapp-thread-panel--docked. Root-paging and the empty-thread
    // auto-close live in ReplyThreadView and ride along unchanged. No
    // onRootPaged: there's no staged banner to refresh — the pane's reply
    // target derives fresh at send. Its own menu scope, like the overlay, so
    // ⌘T pops the catcher on the surface in front of the reader.
    private func threadPane(_ rootID: Int64) -> some View {
        VStack(spacing: 0) {
            ReplyThreadView(model: model, rootID: rootID, isGroup: isGroup, transcript: theme.transcript, docked: true,
                            jumpTarget: threadJump, jumpTick: threadJumpTick,
                            onClose: closeThread,
                            row: { m, showSender in
                                threadBubble(m, showSender: showSender, pane: true)
                            })
            // An ended DM refuses new messages — the pane goes composer-less,
            // like the channel bar giving way to the closed banner.
            if !model.dmClosed {
                Divider()
                paneComposer
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        // The web dock's background: var(--panel), not the overlay's frosted
        // material — a flush column sits on the window, not over the feed.
        .background(theme.panel.resolved(scheme))
        .environment(\.messageMenuScope, threadMenuScope)
        // The web dock is a complementary landmark ("Reply thread"); the
        // panel content inside carries the header/controls.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reply thread")
        // Track this column's window frame so a drop can be routed by where
        // it landed (dropTarget(at:)) — read lazily (see threadPaneFrame).
        .trackingFrame(into: threadPaneFrame)
    }

    // The pane's composer — a SECOND MessageComposerBar over its own state
    // set. fixedReply marks it a pane bar (no reply banner, no ✕ — the
    // target is the thread's root, derived fresh at send in sendPaneDraft);
    // commands stay off, so "/" text sends verbatim (spec risk 3). The edit
    // banner DOES render here (§10.5): editing a thread reply from the pane
    // is legitimate, with its ✕ cancelling back to the plain reply state.
    private var paneComposer: some View {
        MessageComposerBar(
            model: model,
            theme: theme,
            fixedReply: { threadRootID.map { model.threadReplyRef(root: $0) } },
            allowCommands: false,
            placeholder: "Reply…",
            isActive: isActive,
            // The pane never takes the caret on app activation — the channel
            // bar does (see its focusOnActivate). Opening the thread, replying
            // to a pane bubble and a notification landing all still focus here
            // explicitly; this is only about coming back to the app.
            focusOnActivate: false,
            settled: settled,
            formatAsYouType: formatAsYouType,
            roster: roster,
            myUserId: myUserId,
            hasBot: hasBot,
            appCommands: [],
            hostRows: [],
            mentionAvatar: mentionAvatar,
            draft: $paneDraft,
            composerFocused: $paneFocused,
            controller: paneController,
            staged: paneStaged,
            sendQueued: paneSendQueued,
            replyTo: nil,
            editingID: paneEditingID,
            routeNotice: nil,
            busyText: paneBusyText,
            onSend: sendPaneDraft,
            onPickFiles: defaultCommand == nil ? { pickFiles(into: .pane) } : nil,
            onUnstage: { s in
                paneStaged.removeAll { $0.id == s.id }
                firePaneQueuedSend() // cancels or releases a queued send
            },
            onCancelReply: {}, // never rendered — fixedReply is non-nil
            onCancelEdit: cancelPaneEdit,
            onDraftChanged: { text in
                // Same thread, same typing beats; no "/" host pre-warm — the
                // pane runs no commands.
                model.typingBeat(active: !text.isEmpty && paneEditingID == nil)
            },
            onEscapeFallback: {
                // The pane's ladder, innermost first (after the bar's own
                // typeahead): an armed edit cancels — the same peel as its
                // banner ✕, handled here too so it doesn't hinge on AppKit's
                // key-equivalent-vs-keyDown order — then typed content makes
                // Escape a no-op (keyboard Escape is never destructive of a
                // draft or staged files, the channel bar's rule; a deliberate
                // close with content is the ✕), and only an EMPTY pane
                // composer closes the thread — the overlay's contract.
                if paneEditingID != nil {
                    cancelPaneEdit()
                    return true
                }
                if paneHasContent { return false }
                closeThread()
                return true
            },
            ownsCancelKey: paneFocused,
            onEditLatest: {
                // ↑ edits the latest own message IN THIS THREAD (root
                // included — it's pinned right here), not the channel's.
                guard let rootID = threadRootID,
                      let last = ChatFeedModel.threadItems(in: model.messages, root: rootID)
                          .last(where: { $0.mine && !$0.action })
                else { return false }
                startPaneEdit(last)
                return true
            },
            onStagePaste: defaultCommand == nil ? { stagePasteboard($0, into: .pane) } : nil,
            onStageDrop: defaultCommand == nil ? { stageDrop($0, into: .pane) } : nil,
            panel: EmptyView()
        )
    }

    private var paneHasContent: Bool {
        !paneDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !paneStaged.isEmpty
    }

    private var paneUploadsInFlight: Bool {
        paneStaged.contains { $0.attachment == nil }
    }

    private var paneWireDraft: String {
        let wire = paneController.serializedMarkdown(escapeLiterals: !formatAsYouType)
        return wire.isEmpty ? paneDraft : wire
    }

    // The pane's send: a replyTo reply flagged thread-only (ReplyRef.thread
    // — it lives in the thread, never as a main-feed bubble; Slack's model)
    // — no command routing, no default-command detour (matching the web pane
    // composer). The reply target derives FRESH here (ChatFeedModel
    // .threadReplyRef): the root may have paged in since the pane opened, and
    // a loaded root snapshots better than the frozen quote.
    private func sendPaneDraft() {
        // An edit replaces the message in place — same rule as the channel bar.
        if let id = paneEditingID {
            if model.edit(id, text: paneWireDraft) { cancelPaneEdit() }
            return
        }
        guard thread.allowedReplyTypes.allowsThread else {
            showFeedNote("Threaded replies are not enabled for this group.")
            return
        }
        guard paneHasContent, let rootID = threadRootID else { return }
        // Mid-upload, the send queues instead of blocking (web PR #269).
        guard !paneUploadsInFlight else {
            paneSendQueued = true
            return
        }
        // Only clear once the send reaches the socket — a down socket keeps
        // the draft to resend, never silently drops it (the web's rule).
        if model.send(paneWireDraft, attachments: paneStaged.compactMap(\.attachment),
                      replyTo: model.threadReplyRef(root: rootID).inThread()) {
            paneDraft = ""
            paneStaged = []
            paneSendQueued = false
            paneFocused = true // the next reply continues the thread (web parity)
        }
    }

    private func firePaneQueuedSend() {
        guard paneSendQueued else { return }
        guard paneHasContent else {
            paneSendQueued = false
            return
        }
        if !paneUploadsInFlight {
            paneSendQueued = false
            sendPaneDraft()
        }
    }

    private func startPaneEdit(_ m: ChatFeedModel.Message) {
        paneEditingID = m.id
        paneDraft = m.raw.text ?? m.text
        paneFocused = true
    }

    private func cancelPaneEdit() {
        paneEditingID = nil
        paneDraft = ""
    }

    private func openSenderAvatar(_ source: AvatarSource, image: PlatformImage,
                                  frame: CGRect, name: String) {
        // A distinct presentation ID prevents a late decode from reopening a
        // dismissed photo or replacing one clicked in the meantime.
        let id = "avatar|" + UUID().uuidString
        app.lightbox = LightboxItem(id: id, name: name, image: image, sourceFrame: frame)
        Task {
            guard let full = await BlobImageLoader.shared.image(source),
                  app.lightbox?.id == id else { return }
            app.lightbox = LightboxItem(id: id, name: name, image: full, sourceFrame: frame)
        }
    }

    // The feed hands the lightbox its downsampled thumbnail so the zoom opens
    // instantly; the full-fidelity decode (off-main, cached under its own size
    // class) swaps in underneath once it lands — unless the lightbox has
    // already moved on or closed. (Animated GIFs decode full in the feed, so
    // the swap is a cache hit and a no-op.)
    private func upgradeLightbox(_ att: Attachment, frame: CGRect) {
        guard let source = model.blobSource(att) else { return }
        Task {
            guard let full = await BlobImageLoader.shared.image(source),
                  app.lightbox?.id == att.id else { return }
            app.lightbox = LightboxItem(id: att.id, name: att.name,
                                        image: full, sourceFrame: frame)
        }
    }

    // One catalog for the feed and the thread view — reply/edit/delete/copy/
    // react (the feed adds Show Times), plus Mute/Unmute-sender (#578) on
    // others' uid-carrying messages (uid-less legacy ones can't be keyed).
    private func messageActions(_ m: ChatFeedModel.Message, times: Bool) -> MessageActions {
        var actions = MessageActions(
            canEdit: model.canEdit(m),
            onReply: { startReply(m) },
            onReplyInThread: { replyInThread(m) },
            onEdit: { startEdit(m) },
            onDelete: { model.deleteMessage(m.id) },
            onCopy: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(m.text, forType: .string)
            },
            onReact: { emoji in model.toggleReaction(m.id, emoji: emoji) })
        // "Convert to thread" — only where there IS an inline chain under this
        // message to move, which is also what keeps it off a message nobody
        // answered and off the pane's bubbles (nothing inline hangs off one).
        // Anyone in the chat may convert: it reorganises where messages render,
        // it doesn't touch what anyone wrote. The gate is the folded flag (this
        // runs for every row on screen); the chain itself is walked at the
        // click, so what moves is what's on screen at that moment.
        if m.hasInlineChain {
            actions.onConvertToThread = {
                let ids = ChatFeedModel.inlineChainIDs(in: model.messages, root: m.id)
                if !ids.isEmpty { convertTarget = ConvertTarget(root: m.id, ids: ids) }
            }
        }
        if times && themeName != "gather" {
            // Read when the menu opens: a row doesn't rebuild as times toggle.
            actions.timesShownLive = { FeedTimes.shared.shown }
            actions.onToggleTimes = { FeedTimes.shared.toggle() }
        }
        // 🤖 Edit's 15-minute window is a clock: asked when the menu opens,
        // since a table row isn't rebuilt as it passes.
        actions.canEditLive = { [model] in model.canEdit(m) }
        if let onMutePerson, !m.mine, let uid = m.raw.uid, !uid.isEmpty {
            let muted = model.mutedPeople.contains(uid)
            actions.senderMuted = muted
            actions.senderLabel = model.senderName(m)
            actions.onMutePerson = { onMutePerson(uid, !muted) }
        }
        // Report to the space's admins (#578) — same gate as the mute: never
        // your own messages, and a uid to report (legacy uid-less messages
        // name no one).
        if let onReport, !m.mine, let uid = m.raw.uid, !uid.isEmpty {
            actions.onReport = { onReport(m) }
        }
        actions.restrictReplies(to: thread.allowedReplyTypes)
        return actions
    }

    // Routing (spec §10.5): Reply/Edit on a bubble rendered INSIDE the docked
    // pane target the PANE's bar — Reply just puts the caret there (its fixed
    // reply already targets this thread's root), Edit stages on it. Main-feed
    // bubbles keep the channel bar (messageActions above), unchanged.
    private func paneMessageActions(_ m: ChatFeedModel.Message) -> MessageActions {
        var actions = messageActions(m, times: false)
        actions.onReply = { paneFocused = true }
        // "Reply in Thread" from inside the pane would resolve to the thread
        // already open and do exactly what Reply does here (put the caret in
        // the pane's bar) — two rows for one act is noise, so the pane's
        // menus omit it. (The web keeps it as a harmless refocus; the Mac
        // NSMenu is denser, so it drops.)
        actions.onReplyInThread = nil
        // Nor "Convert to thread": a bubble in the pane is already in a thread,
        // so inlineChainIDs finds nothing under it anyway — except on the
        // thread's own ROOT, which can still have inline replies out in the
        // feed. Tidying those is a thing you do while looking at the feed.
        actions.onConvertToThread = nil
        actions.onEdit = { startPaneEdit(m) }
        actions.restrictReplies(to: thread.allowedReplyTypes, inThread: true)
        return actions
    }

    @ViewBuilder
    private func threadBubble(_ m: ChatFeedModel.Message, showSender: Bool,
                              pane: Bool = false) -> some View {
        // The muted fold holds inside the thread view too (#578).
        if model.foldsAsMuted(m) {
            MutedMessageStub { model.revealMuted(m.id) }
        } else {
            threadMessageBubble(m, showSender: showSender, pane: pane)
        }
    }

    private func threadMessageBubble(_ m: ChatFeedModel.Message, showSender: Bool,
                                     pane: Bool = false) -> some View {
        MessageBubble(message: m, showSender: showSender,
                      senderName: model.senderName(m),
                   senderAvatar: m.raw.uid.flatMap(mentionAvatar),
                          onAvatarTap: { source, image, frame in
                              openSenderAvatar(source, image: image, frame: frame, name: model.senderName(m))
                          },
                      theme: theme,
                      blobSource: { att in model.blobSource(att) },
                      onImageTap: { att, image, frame in
                          app.lightbox = LightboxItem(id: att.id, name: att.name,
                                                      image: image, sourceFrame: frame)
                          upgradeLightbox(att, frame: frame)
                      },
                      onFileTap: { att in download(att) },
                      onVideoTap: { att, frame in playVideo(att, from: frame) },
                      downloading: videoDownload,
                      actions: pane ? paneMessageActions(m) : messageActions(m, times: false),
                      dragItem: { att in
                          guard att.isImage || att.isVideo else { return nil }
                          return AttachmentDragItem(filename: att.name ?? (att.isImage ? "photo.jpg" : "video.mp4"),
                                                    mimeType: att.type, isImage: att.isImage,
                                                    fetch: { await model.blobData(att) })
                      },
                      unfurl: { url in await model.unfurl(url) },
                      onYouTube: { videoID, start, frame in
                          app.youtubeLightbox = YouTubeLightboxItem(videoID: videoID, start: start,
                                                                    sourceFrame: frame)
                      })
        // The jump wave, on the thread surface (jumpIntoThread's target).
        .jumpWave(on: m.id == threadDanceID, tick: threadDanceTick)
        .modifier(MessageRowHover(enabled: themeName == "gather", id: m.id,
                                  actions: pane ? paneMessageActions(m) : messageActions(m, times: false)))
    }

    // A jump whose target lives only in its thread — loaded, but absent from
    // the transcript (mainFeedItems: a thread reply with its root on screen):
    // open the docked pane on the root (a no-op when already open there),
    // then land on THAT reply inside it and wave it — the feed jump's two
    // beats, on the pane. The web lands inside .chatapp-thread-msgs the same
    // way, so a search hit or media-sheet jump never dead-ends on "the
    // newest reply" instead of the one asked for.
    private func jumpIntoThread(_ target: ChatFeedModel.Message) {
        guard let root = ChatFeedModel.threadRootID(of: target) else { return }
        openThread(root)
        threadJump = target.id
        threadJumpTick += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            threadDanceID = target.id
            threadDanceTick += 1
        }
    }

    // "Reply in Thread" (thread-pane spec §3.5; web openReplyThread): open the
    // message's thread — threadTarget semantics, so a message already IN a
    // thread continues it while anything else roots a NEW thread on itself —
    // with the caret in the pane's bar (openThread claims that focus). The
    // thread already open on that root: just the caret, the same as Reply on
    // one of the pane's own bubbles. This verb is the ONLY way a thread ever
    // begins; nothing is absorbed into one by replying.
    private func replyInThread(_ m: ChatFeedModel.Message) {
        guard thread.allowedReplyTypes.allowsThread else { return }
        guard let rootID = model.threadTarget(for: m).id, rootID > 0 else { return }
        if threadRootID == rootID {
            if threadDocked { paneFocused = true } else { stageThreadReply() }
        } else {
            openThread(rootID)
        }
    }

    private func openThread(_ rootID: Int64) {
        // Whether the right column is ALREADY standing, read before
        // closeThreadList() below clears the flag it depends on.
        let columnStanding = showThreadList || threadRootID != nil
        // One right dock: a thread takes it back from the Threads list,
        // however the thread was opened (a row, a tally, a jump) — the list is
        // never left over the pane. Ahead of the guard, so a row for the
        // thread ALREADY open still returns you to it, caret and all: the
        // guard below leaves early, and nothing after it would run.
        if showThreadList {
            // Same transaction as the open below where one follows the other,
            // so the column's contents cross-fade once instead of racing two
            // animations against each other.
            closeThreadList()
            if threadRootID == rootID { return }
        }
        guard rootID > 0, threadRootID != rootID else { return }
        // A fresh open lands at the newest reply — never on a stale jump
        // target from an earlier one (jumpIntoThread re-aims right after).
        threadJump = nil
        // Switching roots with the pane open: the old thread's half-typed
        // draft or in-flight edit must not leak into the new one.
        if threadDocked, threadRootID != nil { resetPaneComposer() }
        // Animate the ARRIVAL of the column, not a swap inside one that is
        // already standing: coming from the list, the cross-fade above is the
        // whole transition, and animating the mount as well is what made a
        // first-time pane grow into place.
        if columnStanding {
            threadRootID = rootID
        } else {
            withAnimation(.easeOut(duration: 0.18)) { threadRootID = rootID }
        }
        if threadDocked {
            // The channel bar stays on the channel — no staging; the pane's
            // composer derives its reply fresh at send. Opening puts the
            // caret in the pane's bar (its onAppear claims focus on first
            // mount; this write covers a root SWITCH, when the bar is
            // already mounted — the channel field resigns via onFocusChange).
            paneFocused = true
        } else {
            stageThreadReply()
        }
    }

    // Stage the composer's reply on the thread's root — the view's composer
    // contract ("Replying to <root author>"). A reply displaces an in-flight
    // edit; desktop focuses the composer, like the web. Flagged thread-only:
    // a send from an open thread view lives in the thread (the same flag the
    // docked pane's bar sets), never as a main-feed bubble.
    private func stageThreadReply() {
        guard thread.allowedReplyTypes.allowsThread else { return }
        guard let rootID = threadRootID else { return }
        editingID = nil
        replyTo = model.threadReplyRef(root: rootID).inThread()
        composerFocused = true
    }

    private func closeThread() {
        guard let rootID = threadRootID else { return }
        withAnimation(.easeOut(duration: 0.15)) { threadRootID = nil }
        threadJump = nil
        if threadDocked {
            // The pane's composer dies with the pane (the web's docked pane
            // block is destroyed on close); focus returns to the channel bar
            // — but only on the pane actually on screen: every visited space
            // stays mounted hidden, and the empty-thread auto-close fires on
            // parked views too, which must never steal first responder from
            // the visible space (the same isActive gate every focus claim
            // in this file wears).
            resetPaneComposer()
            paneFocused = false
            if isActive { composerFocused = true }
        } else {
            // Leaving the overlay drops its staged reply — never an unrelated
            // one staged since (an edit clears replyTo itself, so that
            // survives). Docked, a reply armed on the root from the MAIN feed
            // is the reader's own staging — leave it alone.
            if replyTo?.id == rootID { replyTo = nil }
        }
    }

    // ---- the docked pane's composer state (thread-pane spec §6) ------------

    private func resetPaneComposer() {
        paneDraft = ""
        paneStaged = []
        paneEditingID = nil
        paneSendQueued = false
        paneBusyText = nil
    }

    // ---- reply / edit staging (the composer banners) ----------------------

    private func startReply(_ m: ChatFeedModel.Message) {
        guard thread.allowedReplyTypes.allowsQuote else { return }
        editingID = nil
        // Belt for the parked overlay path. Mac v1 always docks
        // (`threadDocked` is a constant true), and docked pane bubbles route
        // to the pane's own bar (paneMessageActions), so this branch is
        // unreachable today — it exists so the overlay layout, if it's ever
        // switched back on here, can't regress the way it would without it:
        // under the overlay the channel bar IS the open thread's reply box, so
        // a Reply on one of the view's bubbles must stage the root WITH the
        // thread flag rather than quote that bubble into the transcript.
        if let rootID = threadRootID, !threadDocked, model.threadTarget(for: m).id == rootID {
            stageThreadReply()
            return
        }
        // Plain Reply quotes the EXACT message tapped — never a root walk.
        // Replying to a reply stacks another quote in the feed; joining a
        // thread is the other verb's job ("Reply in Thread"), and only that
        // verb's.
        replyTo = model.quoteTarget(for: m)
        composerFocused = true
    }

    // While the OVERLAY thread view is open its staged reply IS the view's
    // composer state — cancelling it (the banner's ✕, or Escape via
    // .cancelAction) means leaving the thread, web parity. Docked, the
    // channel bar's banner is always the reader's own staging: cancel just
    // cancels, and the pane closes through its own Escape/✕.
    private func cancelReply() {
        if threadRootID != nil, !threadDocked { closeThread() } else { replyTo = nil }
    }

    private func startEdit(_ m: ChatFeedModel.Message) {
        replyTo = nil
        editingID = m.id
        draft = m.raw.text ?? m.text
        composerFocused = true
    }

    private func cancelEdit() {
        editingID = nil
        draft = ""
        // Overlay model: an edit inside an open thread view borrowed the
        // composer (startEdit clears replyTo); hand it back so the next send
        // still continues the thread (web cancelEdit). Docked edits ride the
        // pane's own bar (cancelPaneEdit), so nothing to hand back.
        if threadRootID != nil, !threadDocked { stageThreadReply() }
    }

    // A queued send resolves whenever the staged set changes: nothing left to
    // send cancels it; the last upload finishing releases it.
    private func fireQueuedSend() {
        guard sendQueued else { return }
        guard hasContent else {
            sendQueued = false
            return
        }
        if !uploadsInFlight {
            sendQueued = false
            sendDraft()
        }
    }

    // Which composer a staged file lands on: the channel bar or the docked
    // thread pane's. Threaded through the one staging/upload pipeline below
    // so both bars share it — each keeps its own chip list and busy line.
    private enum ComposerTarget { case main, pane }

    private func stagedBinding(_ target: ComposerTarget) -> Binding<[Staged]> {
        target == .main ? $staged : $paneStaged
    }

    private func setStageBusy(_ text: String?, _ target: ComposerTarget) {
        switch target {
        case .main: busyText = text
        case .pane: paneBusyText = text
        }
    }

    // Stage photos / allowlisted documents: read, downscale+re-encode (images),
    // encrypt, upload — all native (ChatFeedModel.uploadImage/uploadFile); the
    // chip flips from spinner to icon when its blob id comes back.
    private func pickFiles(into target: ComposerTarget = .main) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls { stage(url, into: target) }
            switch target {
            case .main: composerFocused = true
            case .pane: paneFocused = true
            }
        }
    }

    // Pasted content (from MacComposerField's paste override): file URLs stage
    // directly; raw image data stages as a PNG (like the web composer's
    // paste-to-upload). Returns whether anything staged, so the field knows
    // the paste was (partly) consumed. Drops ride their own pipeline
    // (stageDrop) — a drag can also carry file PROMISES, which a paste never does.
    private func stagePasteboard(_ pb: NSPasteboard, into target: ComposerTarget = .main) -> Bool {
        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL] {
            let files = urls.filter(\.isFileURL)
            if !files.isEmpty {
                files.forEach { stage($0, into: target) }
                return true
            }
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            guard let data = pb.data(forType: type) else { continue }
            stage(data: data, name: "pasted.png", type: type == .png ? .png : .tiff,
                  into: target)
            return true
        }
        return false
    }

    // ONE pipeline for every AppKit drag (the window drop zone, the composer
    // field's backstop): real file URLs stage directly; file promises — how
    // most apps vend drags (CleanShot, Photos, browsers) — are received into
    // a temp folder and staged from there; raw image data stages as a file.
    // URLs win over promises when a drag carries both, so one item never
    // stages twice.
    @discardableResult
    private func stageDrop(_ pb: NSPasteboard, into target: ComposerTarget = .main) -> Bool {
        // Verification tap (types, never content) — drags arrive in wildly
        // different shapes per source app; this is how the next "my drag
        // doesn't work" gets diagnosed without an instrumented build.
        Logger.identity.info("drop pasteboard types: \((pb.types ?? []).map(\.rawValue).joined(separator: ", "), privacy: .public)")
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            urls.forEach { stage($0, into: target) }
            return true
        }
        if let receivers = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
           !receivers.isEmpty {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("drop-" + UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for receiver in receivers {
                receiver.receivePromisedFiles(atDestination: dir, options: [:],
                                              operationQueue: Self.promiseQueue) { url, error in
                    if let error {
                        Logger.identity.error("drop promise failed: \(String(describing: error), privacy: .public)")
                        return
                    }
                    DispatchQueue.main.async { stage(url, into: target) }
                }
            }
            return true
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            guard let data = pb.data(forType: type) else { continue }
            stage(data: data, name: type == .png ? "dropped.png" : "dropped.tiff",
                  type: type == .png ? .png : .tiff, into: target)
            return true
        }
        return false
    }

    // Promise fulfilment happens off-main (the source app writes the file);
    // staging hops back to main.
    private static let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    private func stage(_ url: URL, into target: ComposerTarget = .main) {
        // A dropped/picked file can be tens of MB — the read happens off main
        // (Data(contentsOf:) is a synchronous disk read on the staging frame,
        // #465's Mac twin).
        Task {
            guard let data = await Task.detached(priority: .userInitiated,
                                                 operation: { try? Data(contentsOf: url) }).value
            else { return }
            stage(data: data, name: url.lastPathComponent,
                  type: UTType(filenameExtension: url.pathExtension), into: target)
        }
    }

    private func stage(data: Data, name: String, type: UTType?,
                       into target: ComposerTarget = .main) {
        // The target bar's chip list (main or the docked pane's) — the whole
        // pipeline below reads/writes through this one binding.
        let staged = stagedBinding(target)
        let isImage = type?.conforms(to: .image) ?? false
        let isVideo = type?.conforms(to: .movie) ?? false
        // Any file type stages — size is the only gate (matching the web).
        if isVideo, data.count > maxVideoUploadBytes {
            setStageBusy("\(name): videos are capped at 50 MB", target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { setStageBusy(nil, target) }
            return
        }
        let entry = Staged(name: name, isImage: isImage)
        staged.wrappedValue.append(entry)
        if isImage {
            // The chip's thumbnail is a full image decode + downscale — off
            // main like the upload's own processing; the chip upgrades from
            // ring-only the moment it lands (same shape as the video poster).
            let entryID = entry.id
            Task {
                if let thumb = await Task.detached(priority: .userInitiated,
                                                   operation: { processImage(data, maxDim: 288) }).value,
                   let i = staged.wrappedValue.firstIndex(where: { $0.id == entryID }) {
                    staged.wrappedValue[i].preview = PlatformImage(data: thumb.bytes)
                }
            }
        }
        if isVideo {
            // Poster thumbnails arrive async — the chip upgrades from ring-only
            // to a real frame the moment extraction lands.
            let entryID = entry.id
            Task {
                if let poster = await videoPosterImage(data: data, mimeType: type?.preferredMIMEType),
                   let i = staged.wrappedValue.firstIndex(where: { $0.id == entryID }) {
                    staged.wrappedValue[i].preview = poster
                }
            }
        }
        let onProgress: @MainActor (Double) -> Void = { p in
            if let i = staged.wrappedValue.firstIndex(where: { $0.id == entry.id }) {
                staged.wrappedValue[i].progress = p
            }
        }
        Task {
            let att: Attachment?
            if isImage {
                att = await model.uploadImage(data, name: name, onProgress: onProgress)
            } else if isVideo {
                att = await model.uploadVideo(data, name: name, mimeType: type?.preferredMIMEType,
                                              onProgress: onProgress)
            } else {
                att = await model.uploadFile(data, name: name, mimeType: type?.preferredMIMEType,
                                             onProgress: onProgress)
            }
            if let att, let i = staged.wrappedValue.firstIndex(where: { $0.id == entry.id }) {
                staged.wrappedValue[i].attachment = att
            } else {
                staged.wrappedValue.removeAll { $0.id == entry.id }
                if att == nil { setStageBusy("couldn't upload \(name)", target) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { setStageBusy(nil, target) }
            }
            // The batch resolving may release a queued send — on ITS bar.
            switch target {
            case .main: fireQueuedSend()
            case .pane: firePaneQueuedSend()
            }
        }
    }

    // A pending open-on-message request (search, or a notification tap's
    // stamped message): once this feed is the target and ready, land on the
    // message — jump() pages back for it through reveal() when it isn't
    // loaded, so a target that can't be reached is explained inline like every
    // other jump instead of doing nothing. (This used to carry its own
    // hand-rolled walk ending in a bare `return`.)
    private func consumeJump() {
        guard let j = app.nativeJump, j.thread == threadID, model.ready else { return }
        app.nativeJump = nil
        jump(to: j.message)
    }

    private func jump(to id: Int64) {
        guard let target = model.messages.first(where: { $0.id == id }) else {
            // Not loaded at all — older than the page we hold. Page back for
            // it rather than doing nothing: this is the ordinary case for the
            // quote card above a plain reply on a cold-opened chat.
            reveal(id)
            return
        }
        guard Self.showsMessage(target, themeName: themeName) else { return }
        // Loaded but not in the transcript = a thread-only reply whose root
        // is loaded (mainFeedItems): its bubble is in the pane, so land
        // there. (With the root unloaded it degrades to an inline bubble and
        // the ordinary scroll below finds it.)
        if !feedShows(id) {
            jumpIntoThread(target)
            return
        }
        // 🤖 The table holds every loaded row and knows where each one is.
        // Already fully in view? Don't yank the feed — just wave where it
        // stands. Otherwise land it near the top, leaving headroom above so
        // the wave's tiptoe stretch + wag never clip at the viewport edge,
        // and wave once the scroll has landed.
        let row = model.viewID(for: id)
        if table.isRowVisible(id: row) {
            danceID = id
            danceTick += 1
            return
        }
        table.scrollTo(id: row, topFraction: 0.06, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            danceID = id
            danceTick += 1
        }
    }

    // Page history back for a jump target that isn't loaded, then land on it —
    // the web's revealMessage. Never a silent no-op: the wait says so inline,
    // and a walk that can't reach the message says which kind of can't
    // (deleted vs. further back than one jump goes). One walk at a time.
    //
    // Cannot recurse: model.pageBack returning .found means the message IS in
    // model.messages, so the jump below takes its loaded path and can't come
    // back here.
    private func reveal(_ id: Int64) {
        guard revealing == nil, id > 0 else { return }
        revealing = id
        showFeedNote("Looking for that message…", sticky: true) // the outcome replaces it
        Task {
            let reach = await model.pageBack(to: id)
            revealing = nil
            showFeedNote(ChatFeedModel.jumpReachNote(reach))
            guard reach == .found, model.messages.contains(where: { $0.id == id }) else { return }
            try? await Task.sleep(nanoseconds: 150_000_000) // let the prepended rows land
            jump(to: id)
        }
    }

    // The note answers something the reader just did, so it clears itself
    // rather than going stale behind a thread switch — the transient-status
    // convention busyText/routeNotice already use here. A note that's still
    // true while work is in flight ("Looking for that message…") is `sticky`:
    // it's replaced by the outcome, never timed out from under a walk that
    // runs long. The generation counter keeps every clear cancel-safe, like
    // routeNoticeGen.
    private static let feedNoteSeconds: TimeInterval = 6
    private func showFeedNote(_ text: String?, sticky: Bool = false) {
        feedNote = text
        feedNoteGen += 1
        guard text != nil, !sticky else { return }
        let gen = feedNoteGen
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.feedNoteSeconds) {
            if feedNoteGen == gen { feedNote = nil }
        }
    }

    // Download an attachment: fetch + decrypt, save straight to ~/Downloads
    // (unique name, Finder reveal) — the same Safari-like convention the
    // webview's WKDownload path uses. Writing plaintext is fine here: it's the
    // member's own deliberate save, exactly like the web's file-chip click.
    private func download(_ att: Attachment) {
        Task {
            guard let data = await model.blobData(att) else { return }
            save(data, name: att.name ?? "file")
        }
    }

    private func save(_ data: Data, name: String) {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dest = uniqueDestination(in: dir, filename: name)
        guard (try? data.write(to: dest, options: .atomic)) != nil else { return }
        NSWorkspace.shared.activateFileViewerSelecting([dest])
    }

    // Play a video in the lightbox: decrypt into memory, serve it to AVPlayer
    // through MemoryVideoAsset (never touching disk). The web's canPlayType
    // probe becomes AVAsset's isPlayable — an unplayable codec falls back to
    // a plain download, like the web's download-only card.
    private func playVideo(_ att: Attachment, from frame: CGRect) {
        Task {
            // No filename caption under the composer — the video card grows its
            // own progress ring (videoDownload below), which is feedback enough.
            // The web's 150ms grace: only a fetch that outlives it grows a ring.
            let started = Date()
            defer {
                busyText = nil
                videoDownload = nil
            }
            let data = await model.blobData(att) { progress in
                guard Date().timeIntervalSince(started) > 0.15 else { return }
                videoDownload = (att.id, progress)
            }
            guard let data else {
                busyText = "couldn't fetch that video"
                try? await Task.sleep(for: .seconds(2))
                return
            }
            let loader = MemoryVideoAsset(data: data, mimeType: att.type)
            let asset = loader.makeAsset()
            let playable = (try? await asset.load(.isPlayable)) ?? false
            guard playable else {
                save(data, name: att.name ?? "video")
                return
            }
            app.videoLightbox = VideoLightboxItem(
                id: att.id, name: att.name,
                player: AVPlayer(playerItem: AVPlayerItem(asset: asset)),
                loader: loader,
                videoSize: CGSize(width: att.w ?? 0, height: att.h ?? 0),
                sourceFrame: frame)
        }
    }

    // "name.ext", then "name 2.ext", … — the Finder convention (the same helper
    // as ChatFeedWebView's; folds into one place when the webview retires).
    private func uniqueDestination(in dir: URL, filename: String) -> URL {
        let fm = FileManager.default
        let name = filename.isEmpty ? "download" : filename
        var candidate = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var n = 2
        repeat {
            let next = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = dir.appendingPathComponent(next)
            n += 1
        } while fm.fileExists(atPath: candidate.path)
        return candidate
    }
}

// 🤖 Lets the container's `.equatable()` skip this body when nothing it draws
// changed. NativeChatView re-inits the feed on every ThreadStore publish (a
// presence beat, a sidebar preview after a message in ANOTHER chat) and every
// MacAppState publish; without this, each one re-ran the O(loaded history)
// body in every mounted feed. Only inputs are compared — the model, @State
// and environment drive the body by themselves, as always.
//
// Deliberately NOT compared:
// - The closures. A skipped update keeps the OLD view value, closures and
//   all, so every closure the container passes must read live state at call
//   time (weak store, @State) and never capture a value that can go stale.
// - The thread's sidebar-only fields (preview, lastAt, unread, lastMine,
//   presence) and the roster's presence — they change constantly and the
//   feed shows none of them (sender names, mentions and mutes reach the
//   model through NativeFeedModelCache instead).
extension NativeFeedView: Equatable {
    static func == (lhs: NativeFeedView, rhs: NativeFeedView) -> Bool {
        lhs.isGroup == rhs.isGroup
            && lhs.isActive == rhs.isActive
            && lhs.myUserId == rhs.myUserId
            && lhs.instance == rhs.instance
            && lhs.instanceKeyB64 == rhs.instanceKeyB64
            && lhs.store === rhs.store
            && lhs.app === rhs.app
            && feedFields(lhs.thread) == feedFields(rhs.thread)
            && lhs.roster.count == rhs.roster.count
            && zip(lhs.roster, rhs.roster).allSatisfy { feedFields($0) == feedFields($1) }
    }

    private static func feedFields(_ t: ChatThread) -> ChatThread {
        var t = t
        t.preview = ""
        t.lastAt = 0
        t.unread = false
        t.lastMine = nil
        t.presence = nil
        return t
    }

    private static func feedFields(_ e: RosterEntry) -> RosterEntry {
        var e = e
        e.presence = nil
        return e
    }
}

// 🤖 The MacAppState values the feed reacts to, observed HERE rather than by
// NativeFeedView: a MacAppState publish re-runs this empty body, not the
// feed's. The handlers come from the feed's latest body pass, so they see the
// same state the old in-feed onChange closures did.
private struct FeedAppSignals: View {
    @EnvironmentObject private var app: MacAppState
    let onJump: () -> Void
    let onThreadList: () -> Void
    let onReplyLatest: () -> Void
    let onReplyInThreadLatest: () -> Void
    let onReactLatest: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: app.nativeJump) { _, _ in onJump() }
            .onChange(of: app.nativeReplyThreadList) { _, _ in onThreadList() }
            .onChange(of: app.replyLatestTick) { _, _ in onReplyLatest() }
            .onChange(of: app.replyInThreadLatestTick) { _, _ in onReplyInThreadLatest() }
            .onChange(of: app.reactLatestTick) { _, _ in onReactLatest() }
    }
}
