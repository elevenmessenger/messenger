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
    // Live row frames in the scroll viewport, written by row geometry probes and
    // read imperatively by jump(). A plain reference (NOT @State): frames change
    // on every scroll tick, and none of the UI derives from them — state here
    // would re-render the whole list per tick.
    // ObservableObject (with no @Published — geometry writes must never
    // re-render the list) so @StateObject pins ONE instance across struct
    // re-inits: the swipe monitor closure and the geometry probes have to be
    // reading and writing the same store.
    private final class FrameStore: ObservableObject {
        var rows: [Int64: CGRect] = [:]
        var viewport: CGSize = .zero
        // Keep the previous text size's bottom reading: onChange may run
        // after geometry has already been replaced by the enlarged rows.
        var textLayout: (size: CGFloat, nearBottom: Bool)?
        var previousTextLayout: (size: CGFloat, nearBottom: Bool)?

        func recordTextLayout(size: CGFloat, lastRow: CGRect) {
            if let textLayout, textLayout.size != size {
                previousTextLayout = textLayout
            }
            textLayout = (size, FeedGeometry.isNearBottom(
                lastRow: lastRow, viewportHeight: viewport.height))
        }

        func wasNearBottom(textSize: CGFloat) -> Bool? {
            if let textLayout, textLayout.size == textSize { return textLayout.nearBottom }
            if let previousTextLayout, previousTextLayout.size == textSize {
                return previousTextLayout.nearBottom
            }
            return nil
        }
        // RootView keeps every opened instance's pane MOUNTED at opacity 0, so
        // hidden panes share the visible one's frame; the swipe monitor must
        // only act for the pane actually on screen. A box (not view state) so
        // the monitor closure reads the live value.
        var isActive = true
        // Debounces the scroll-position capture (the per-thread anchor): the
        // wheel monitor fires per tick, and reading the row frames mid-fling
        // is churn for nothing — capture once the scroll goes quiet.
        var anchorDebounce: DispatchWorkItem?
        // Throttle stamp for the DURING-scroll captures. The trailing
        // debounce alone lost the race that mattered: scroll up, click
        // another chat within a beat — teardown cancelled the pending
        // capture and no anchor was ever saved (Paul's "state isn't being
        // saved at all"). Capturing every ~150ms mid-scroll keeps the anchor
        // never more than a few frames stale, whatever happens next.
        var lastCaptureAt: TimeInterval = 0
        // The reader's own hands on the feed: when they last moved it (a
        // scroll, or a mouse drag — selecting text autoscrolls with no scroll
        // events at all), and whether a drag is still down. The self-correcting
        // scroll loops read these and hold off: moving the offset under a live
        // drag turns a text selection into a scroll, and a quiet read into a
        // jump.
        var lastInputAt: TimeInterval = 0
        var dragging = false
        // The centre-row reading taken at that moment — the prepend
        // re-anchor's reference. Kept CURRENT as the reader moves the feed
        // rather than read once when a page fetch starts: the fetch is a real
        // network round-trip plus a decrypt, and a reading from before it
        // would put the reader back where they were when it began (a
        // scrolled-away-by-itself feed). Stale only while nothing is moving —
        // when it is stale, it is also still correct.
        var centreRef: NativeFeedModelCache.FeedScrollAnchor?
        // Coalesces the re-pin that follows a viewport resize: a live divider
        // drag fires per pixel, and one verify loop per tick would fight
        // itself. One pin, a beat after the size settles.
        var resizePinDebounce: DispatchWorkItem?
        // The live scroll loop's generation. All three of this file's
        // self-correcting loops — pinUntilSettled, settleBottomGently and
        // restoreUntilSettled — run across many runloop turns, and the resize
        // debounce above only cancels a pin that has not STARTED. So a second
        // trigger (another keystroke widening the composer, a message landing
        // mid-restore) used to start a second loop beside the first, each
        // issuing its own scrollTo from its own round of geometry — which is
        // the "jumping around" the reader sees. A fresh loop takes the next
        // generation; every continuation in all three re-checks that it still
        // holds the current one and stands down if it doesn't.
        var pinGeneration = 0
    }
    @StateObject private var frames = FrameStore()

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
        // EVERY open starts hidden until its position verifiably lands —
        // bottom pin or anchor restore alike. The first cut of this revealed
        // parked models from the first frame ("instant"), but rows
        // materialise with real heights after that frame, and with tall
        // bubbles (code blocks) the correction was a visible jump on every
        // switch — Paul's report, twice. A parked model settles in a verify
        // round or two (~50–100ms of pane background), which reads as a fast
        // render; a visible jump reads as broken. No jumps > instant.
        _settled = State(initialValue: false)
        // 🤖 Decided HERE, not in onAppear: the first body pass already lays
        // out whatever the window admits, and a parked model hands us its
        // whole history — onAppear would be one full-history layout too late.
        let anchorRow = instance.flatMap { app.feedScrollAnchors[$0.id + "|" + thread.id]?.rowID }
        // 🤖 The table opens on the same saved position (its own terms: the
        // row's top as a fraction of the viewport). Inside the autoclosure, so
        // only the first init of a mount builds the controller.
        _table = StateObject(wrappedValue: Self.tableController(
            anchor: instance.flatMap { app.feedScrollAnchors[$0.id + "|" + thread.id] }, model: model))
        _windowFloor = State(initialValue: Self.windowFloor(
            ids: model.feedMessages.map(\.id), keeping: anchorRow, rows: Self.renderWindowRows))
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
    // Messages' "Show Times": how far the time gutter is revealed (0…44).
    // Driven continuously by two-finger horizontal swipes over the feed and
    // snapped open/closed on release, or toggled whole from the context menu.
    // Deliberately NOT persisted — it's a peek, not a mode.
    @State private var timesReveal: CGFloat = 0
    // The feed's window frame + the swipe monitor handle, for routing
    // horizontal scroll events (vertical ones pass through untouched). The
    // frame is a LiveFrame — read lazily at scroll-event time, never tracked
    // with a per-frame `onChange(of: CGRect)` (window-resize churn — #899).
    @State private var paneFrame = LiveFrame()
    // The DOCKED THREAD PANE's window frame — despite the name above,
    // paneFrame tracks the FEED column, so routing a drop needs the other
    // half of the split. Same lazy LiveFrame treatment: read only when a
    // drop lands (dropTarget(at:)), never observed. Its anchor dies with the
    // pane, so a closed thread reads .zero — and an empty rect contains
    // nothing, which is exactly "everything goes to the channel composer".
    @State private var threadPaneFrame = LiveFrame()
    @State private var swipeMonitor: Any?
    // The drag monitor's twin handle: mouse input over the feed is how a text
    // selection moves the offset (AppKit autoscrolls the drag), and it emits no
    // scroll events, so the swipe monitor alone can't see it.
    @State private var dragMonitor: Any?
    // Identifies this feed's registration on the shared drop router, so a
    // stale unregister (a thread switch's old feed disappearing after the new
    // one registered the same pane key) can't evict the rightful receiver.
    @State private var dropToken = UUID()
    // True while a horizontal swipe is actively dragging the gutter — the
    // zero-delta release event snaps only when a drag was in flight.
    @State private var draggingTimes = false
    // Use the viewport minus equal 14pt margins on either side.
    // Timestamp space is only needed while timestamps are revealed.
    // State, not a frame-store read: window resizes must re-render the rows.
    static let timeGutter: CGFloat = 44
    @State private var stageWidth: CGFloat = 368
    @State private var viewportHeight: CGFloat = 0

    private func updateStageWidth(_ viewport: CGSize) {
        viewportHeight = viewport.height
        // Quantise wider panes to 16pt steps to limit rewrapping during a
        // divider drag. Narrow panes use every point to keep margins equal.
        let raw = min(660, max(0, viewport.width - 28))
        let stepped = viewport.width < 480 ? raw : (raw / 16).rounded(.down) * 16
        if stepped != stageWidth { stageWidth = stepped }
        if viewport.width > 0, !stageKnown { stageKnown = true }
    }

    private var timesShown: Bool { timesAmount > 0 }
    // 🤖 The gutter's reveal lives in the table's shared model there (see
    // FeedTimesReveal) — the stack keeps it in @State, re-laying its rows.
    private var timesAmount: CGFloat { useTableFeed ? tableTimes.amount : timesReveal }
    private func setTimes(_ amount: CGFloat) {
        if useTableFeed { tableTimes.amount = amount } else { timesReveal = amount }
    }
    // The clip currently downloading + its 0…1 progress; drives the radial
    // ring on its card. Shown only once the fetch outlives the web's 150ms
    // grace, so a cached/fast load never flashes an empty ring.
    @State private var videoDownload: (id: String, progress: Double)?

    // Jump-to-latest: shown once the reader has scrolled a MODERATE distance
    // up — much wider than the 150pt auto-pin slack used elsewhere in this
    // file, so the button doesn't appear for merely reading the newest
    // couple of messages. Toggled by the sentinel's geometry probe below,
    // written only on the boolean's actual edges (not every scroll tick) so
    // it never becomes another per-frame @Published-style re-render source
    // (see the FrameStore comment above on why `frames` itself isn't state).
    @State private var jumpButtonVisible = false
    static let jumpButtonGap: CGFloat = 400
    // Legacy (always-shown) scrollbars claim ~15pt of layout width on the
    // trailing edge, so the scroll CONTENT — and with it the bubbles' right
    // edge — ends short of the ScrollView frame the jump button's overlay
    // measures from. The content probe records the difference so the button
    // hugs the bubbles' actual edge in both scroller modes. Integer-guarded:
    // during a live divider drag viewport and content shrink in lockstep, so
    // the inset is constant and this never becomes a per-pixel re-render.
    @State private var scrollerInset: CGFloat = 0

    private func updateScrollerInset(contentWidth: CGFloat) {
        let inset = max(0, (frames.viewport.width - contentWidth).rounded())
        if inset != scrollerInset { scrollerInset = inset }
    }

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
                    // squeezed to 0, its ScrollView still took its ~160pt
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
            .onAppear { updateStageWidth(CGSize(width: widths.feed, height: viewportHeight)) }
            .onChange(of: widths.feed) { _, width in
                updateStageWidth(CGSize(width: width, height: viewportHeight))
            }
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
            // 🤖 A mounted feed never has its history trimmed under it: the
            // stack keeps its offset from the top when rows above go, which
            // is this file's wedge case. Released at park (onDisappear).
            model.setTrimHold(mountTrimHoldKey, true)
            frames.isActive = isActive
            #if DEBUG
            let probed = frames
            Self._testStackRows = { probed.rows }
            #endif
            installSwipeMonitor()
            installDragMonitor()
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
            frames.isActive = active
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
            if let swipeMonitor { NSEvent.removeMonitor(swipeMonitor) }
            swipeMonitor = nil
            if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
            dragMonitor = nil
            frames.dragging = false
            // One last capture at teardown, belt to the throttle's braces —
            // captureAnchor no-ops if the row frames have already been
            // cleared by the children's own teardown (order isn't
            // guaranteed), in which case the throttled capture stands.
            frames.anchorDebounce?.cancel()
            frames.anchorDebounce = nil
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

    // The feed column — the scrolling transcript, the channel composer inset
    // and the top integrity banner — split out of body so the docked thread
    // pane can sit BESIDE it (spec §6). The paneFrame tracking stays on this
    // column: the times-gutter swipe must never claim scrolls made over the
    // docked pane's own lists.
    // Pagination follows the viewport, not row onAppear: all loaded rows now
    // stay mounted, and mounting a page must not fetch every preceding page.
    // 🤖 Widening the render window comes first: rows already in memory are
    // a free "page", and only a window that already reaches the oldest
    // loaded row goes to the network.
    private func loadOlderAtStart(_ proxy: ScrollViewProxy) {
        guard settled, isActive, model.ready else { return }
        if let firstShown = renderedFirstID, widenWindow() {
            refreshCentreRef()
            DispatchQueue.main.async { reanchorAfterPrepend(proxy, oldest: firstShown) }
            return
        }
        guard !model.exhausted, let oldest = model.feedMessages.first?.id else { return }
        refreshCentreRef()
        Task {
            await model.loadOlder()
            guard model.feedMessages.first?.id != oldest else { return }
            DispatchQueue.main.async { reanchorAfterPrepend(proxy, oldest: oldest) }
        }
    }

    private func reanchorAfterPrepend(_ proxy: ScrollViewProxy, oldest: Int64) {
        // Keep the reader's latest position, including any scrolling they
        // did while the page was being fetched and decrypted.
        if let ref = frames.centreRef,
           feedShows(ref.rowID) {
            proxy.scrollTo(model.viewID(for: ref.rowID), anchor: UnitPoint(x: 0, y: ref.fraction))
        } else {
            proxy.scrollTo(model.viewID(for: oldest), anchor: .top)
        }
    }

    // ---- the render window ---------------------------------------------------
    // 🤖 The feed lays out a WINDOW of the loaded history, not all of it: the
    // newest `renderWindowRows` rows (stretched back to keep a saved scroll
    // anchor) in the same eager VStack, so everything fd890a5e bought — real
    // heights for tall messages, row lifetimes that survive visibility and
    // size changes — holds inside it. What it saves is the cost of the rows
    // nobody is looking at: `sample` of the app switching between long chats
    // had the main thread ~98% busy, ForEach diffing, the scroll commit and
    // the settle loops' layout passes all growing with LOADED rows, because
    // an eager stack builds and measures every one of them on every open.
    // (A LazyVStack is cheaper still — FeedScaleTests measures it beside
    // this — but it goes back to ESTIMATED heights: the harness's sixty-row
    // chat lays out ~1,660pt taller than its real rows, which is the drift
    // every scroll-back and pin had to fight before fd890a5e, and it reopens
    // PR #1541's lazy-row hangs, which were never reproduced or ruled out.
    // The window keeps the layout semantics shipping today.)
    //
    // The window is a FLOOR id: rows from it to the newest render. Arrivals
    // append below it and never move it, so nothing above a reader shifts.
    // It only ever widens while this feed is mounted — on scroll-back to its
    // top (loadOlderAtStart), on a jump or a restore aimed below it — and
    // every open starts narrow again, because the view is rebuilt per thread.
    // nil = render everything loaded.
    @State private var windowFloor: Int64?

    // 🤖 The AppKit table container (FeedTableView), Debug-only behind
    // `defaults write <bundle id> feedEngine table` while it reaches parity
    // (docs/feed-engine-spec.md § Migration step 3). Read once per mount.
    private let useTableFeed = NativeFeedView.tableFeedEnabled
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
    @StateObject private var tableTimes = FeedTimesReveal()
    // 🤖 The table gets no rows until the stage width has been measured once
    // this mount: rows built at the 368pt placeholder all re-wrap a moment
    // later — the "messages kind of jump" on every switch (Paul, 2026-11-05).
    @State private var stageKnown = false
    @State private var tableLoadingOlder = false
    #if DEBUG
    nonisolated(unsafe) static var _testForceTable: Bool? // harness seam (TableFeedTests)
    // The last-mounted table's times gutter — the swipe's model, so a test can
    // move it without synthesising trackpad events.
    nonisolated(unsafe) static weak var _testTableTimes: FeedTimesReveal?
    // The stack's row frames by message id (TableParityTests compares them
    // with the table's rows).
    nonisolated(unsafe) static var _testStackRows: (() -> [Int64: CGRect])?
    #endif
    static var tableFeedEnabled: Bool {
        #if DEBUG
        _testForceTable ?? (FeedEngine.current == FeedEngine.table)
        #elseif PREVIEW
        FeedEngine.current == FeedEngine.table
        #else
        false
        #endif
    }
    #if DEBUG
    // Harness seam (FeedScaleTests): Int.max renders every loaded row — the
    // pre-window feed — so both can be measured in one process.
    nonisolated(unsafe) static var _testWindowRows = 60
    static var renderWindowRows: Int { _testWindowRows }
    #else
    static let renderWindowRows = 60
    #endif

    // The opening floor: the newest `rows` ids, reaching back to keep
    // `anchor` (plus a margin of rows above it, so the restored spot has
    // history to scroll into before the window has to widen). nil when the
    // window would cover everything anyway.
    static func windowFloor(ids: [Int64], keeping anchor: Int64?, rows: Int,
                            margin: Int = 20) -> Int64? {
        guard rows < ids.count else { return nil }
        var start = ids.count - rows
        if let anchor, let i = ids.firstIndex(of: anchor) { start = min(start, max(0, i - margin)) }
        return start == 0 ? nil : ids[start]
    }

    // Where the rendered rows begin in `feed` (ids ascend — the fold keeps
    // them sorted).
    private func windowStart(in feed: [ChatFeedModel.Message]) -> Int {
        guard let floor = windowFloor else { return 0 }
        return feed.firstIndex { $0.id >= floor } ?? 0
    }

    // The first row laid out: the first shown message at or above the floor
    // (windowStart's reading of the shown list, without building that list).
    private var renderedFirstID: Int64? {
        if let floor = windowFloor,
           let m = model.feedMessages.first(where: { $0.id >= floor && shows($0) }) {
            return m.id
        }
        return model.feedMessages.first(where: shows)?.id
    }

    private func rowRendered(_ id: Int64) -> Bool {
        guard let floor = windowFloor else { return true }
        return id >= floor
    }

    // Lower the floor by a window's worth of rows (and far enough to take in
    // `target`, with a few rows of headroom above it). False when there was
    // nothing below the floor to add — the window already reaches the oldest
    // loaded row, and from here on renders everything, so a page the network
    // brings in is shown the moment it lands.
    private func widenWindow(including target: Int64? = nil) -> Bool {
        guard let floor = windowFloor else { return false }
        let ids = model.feedMessages.map(\.id)
        let current = ids.firstIndex { $0 >= floor } ?? 0
        guard current > 0 else {
            windowFloor = nil
            return false
        }
        var next = max(0, current - Self.renderWindowRows)
        if let target, let i = ids.firstIndex(of: target) { next = min(next, max(0, i - 10)) }
        windowFloor = next == 0 ? nil : ids[next]
        return true
    }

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
    // filtered copy of the whole loaded history, and the pin loops, the
    // arrival onChange and the anchor capture asked it on every body pass and
    // settle round: ~20 whole-history filters per thread switch
    // (FeedPerfScenarios, docs/performance.md). The full list is built only
    // where the rows themselves need it (feedRows, the thread pane).
    private func shows(_ m: ChatFeedModel.Message) -> Bool {
        Self.showsMessage(m, themeName: themeName)
    }

    private var lastVisibleMessage: ChatFeedModel.Message? {
        model.feedMessages.last(where: shows) // from the end: the newest is almost always shown
    }

    private func feedShows(_ id: Int64) -> Bool {
        model.feedMessages.contains { $0.id == id && shows($0) }
    }

    // 🤖 The five MacAppState signals this feed answers, shared by both
    // containers. `proxy` is the SwiftUI stack's; nil = the table.
    private func appSignals(_ proxy: ScrollViewProxy?) -> FeedAppSignals {
        FeedAppSignals(
            // Search hits land on their message: page history until the
            // target is loaded, then jump-and-wave.
            onJump: { consumeJump(proxy) },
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
                let offScreen = proxy == nil ? !table.isRowVisible(id: m.viewID) : !rowOnScreen(m.id)
                if threadRootID == nil, offScreen {
                    if let proxy {
                        withAnimation { proxy.scrollTo(m.viewID, anchor: .bottom) }
                    } else {
                        table.scrollIntoView(id: m.viewID)
                    }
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

    // The SwiftUI transcript: a ScrollView over the render window's rows,
    // pinned and restored by the verify loops below.
    private var stackTranscript: some View {
        ScrollViewReader { proxy in
            // Lay out the loaded page explicitly. SwiftUI's lazy-row phase
            // cache was repeatedly invalidating row phases in the hang samples.
            // A regular stack keeps row lifetimes stable through visibility and
            // size changes and reports the actual height of tall messages.
            // 🤖 "The loaded page" is the render window's rows (windowFloor),
            // so an open costs the window, not the whole loaded history.
            ScrollView {
                feedStack { feedRows(proxy) }
                .padding(.vertical, 6)
                // A bounded fallback for a scroll correction whose size
                // measurement has not caught up with the latest layout.
                .padding(.bottom, layoutNudge)
                // Short chats read from the TOP: without this the bottom
                // anchor bottom-aligns content shorter than the viewport.
                .frame(minHeight: max(0, viewportHeight), alignment: .top)
                // 🤖 Gather's row hover: one pointer tracker for the whole
                // transcript, not a tracking view per row (the theme's
                // measured cost — docs/performance.md). On the content, so
                // it scrolls with the rows; installed in every theme so a
                // theme switch never re-identifies the stack.
                .messageHoverSurface()
                // Use the whole transcript extent for jump-button visibility
                // and top-of-history pagination. State only changes when the
                // relevant threshold is crossed.
                .background(GeometryReader { g in
                    let frame = g.frame(in: .named("feed"))
                    let gap = frame.maxY - frames.viewport.height
                    let nearStart = frame.minY > -400
                    Color.clear
                        .onAppear {
                            updateJumpButtonVisible(gap: gap)
                            updateScrollerInset(contentWidth: g.size.width)
                        }
                        .onChange(of: nearStart) { _, near in
                            if near { loadOlderAtStart(proxy) }
                        }
                        .onChange(of: gap) { _, gap in updateJumpButtonVisible(gap: gap) }
                        .onChange(of: g.size.width) { _, w in updateScrollerInset(contentWidth: w) }
                })
            }
            .coordinateSpace(name: "feed")
            // Every bubble's menu catcher registers itself here as it mounts,
            // so ⌘T can pop the right one (issue #392).
            .environment(\.messageMenuScope, menuScope)
            .background(GeometryReader { g in
                Color.clear
                    .onAppear {
                        frames.viewport = g.size
                        viewportHeight = g.size.height
                    }
                    .onChange(of: g.size) { _, s in
                        frames.viewport = s
                        viewportHeight = s.height
                    }
            })
            // Follow the newest message like the web feed's pin-to-bottom —
            // but only when the reader is AT the bottom (or it's their own
            // send). The previous last row still being materialised near the
            // viewport is the "at bottom" signal; yanking someone out of
            // scroll-back for every incoming message made busy groups
            // unreadable. Keyed on the FEED's newest row, not the fold's: a
            // thread-only reply arriving (hidden here, shown in the pane)
            // must neither scroll nor pin the transcript.
            // 🤖 Watched by viewID: our own send's echo swaps the server id
            // in under the same row, and that is no arrival — reading `id`
            // here ran this pin a second time for every message you sent.
            .onChange(of: lastVisibleMessage?.viewID) { old, id in
                guard id != nil else { return }
                // The frame store speaks server ids; map the old row back.
                let oldID = old.flatMap { o in model.feedMessages.last { $0.viewID == o }?.id }
                let mine = lastVisibleMessage?.mine == true
                // Near-bottom only when the previous last row is MATERIALISED
                // near the viewport. Defaulting the unknown case to true
                // treated a reader deep in history (old row destroyed, no
                // frame) as at-the-bottom and yanked them down on arrivals.
                // The shared reading (the row's BOTTOM within slack): this
                // was the last gate still reading the row's TOP, which counted
                // a reader a screenful up INSIDE a tall newest message as "at
                // the bottom" and pulled them down to every arrival.
                let nearBottom = old == nil || FeedGeometry.isNearBottom(
                    lastRow: oldID.flatMap { frames.rows[$0] },
                    viewportHeight: frames.viewport.height)
                // No materialised rows at all while messages exist = the feed
                // is showing blank space (the offset outlived a content
                // shrink) — always re-pin our way out of that.
                let wedged = feedIsWedged()
                // A VERIFIED pin, not a one-shot scrollTo: the send shrinks
                // the composer inset (draft clearing) mid-jump and rows
                // materialise with real heights, so the content can resize
                // under a one-shot target and leave the newest row below the
                // fold — or the viewport clamped past the real end, a fully
                // blank feed. WHICH loop verifies is pinUntilSettled's call,
                // made at its entry for every trigger alike: on a revealed
                // feed with rows on screen, the gentle one — decided now,
                // against the PREVIOUS newest row (the new one has no frame
                // yet). The heavy loop's failed verify jolts to the top of
                // loaded history (its cure for a dematerialised stack), and an
                // arrival whose row materialises taller than the lazy stack's
                // estimate — a photo, a long reply, a link card — fails its
                // first verify every time (measured off-screen, 2026-09-02: a
                // 400pt row lands 165pt below the fold). That jolt and the pin
                // back, on a visible pane, were the "message pane jumping"
                // that followed a notification arriving in the background. A
                // wedge (nothing materialised) or an unrevealed feed keeps the
                // full machinery: the jolt is right there, and hidden.
                guard mine || nearBottom || wedged else { return }
                pinUntilSettled(proxy)
            }
            // The typing bubble appearing at the bottom should scroll into
            // view when the reader is already there.
            .onChange(of: model.typing.isEmpty) { _, empty in
                // Never while the reader's hands are on the feed: someone else
                // starting to type is the weakest reason there is to move the
                // offset, and it lands under live drags all day in a busy group.
                // The shared reading (the row's BOTTOM within slack) — the
                // row's TOP still counted a reader hundreds of points into
                // scroll-back as "at the bottom" whenever the newest message
                // was tall. Same correction as the viewport-resize gate above.
                if !empty, !readerIsDriving(), let last = lastVisibleMessage?.id,
                   FeedGeometry.isNearBottom(lastRow: frames.rows[last],
                                             viewportHeight: frames.viewport.height) {
                    proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                }
            }
            // The composer band is part of this pane's layout, and it moves for
            // more reasons than the old `staged.isEmpty` gate (one boolean edge)
            // could see: a staged photo grows it TWICE — the upload box, then
            // the decoded thumbnail — and a reply banner arming, a draft
            // wrapping to a second line or the window resizing all move it too.
            // Every one of those shrinks the scroll viewport, and SwiftUI keeps
            // the content's offset from the top, so the newest message slides
            // below the fold behind the band. The photo's SECOND growth had no
            // re-pin at all: the jump on uploading a photo. The viewport's own
            // measured height (it is already the inset-reduced height —
            // safeAreaInset shrinks this ScrollView's frame) catches all of
            // them.
            .onChange(of: viewportHeight) { old, new in
                guard old > 0, new != old, let last = lastVisibleMessage?.id,
                      let f = frames.rows[last] else { return }
                // Was the reader at the bottom BEFORE the viewport changed? The
                // rows have not moved yet, so the OLD height is the honest
                // reading — against the new one, a reader the band has just
                // covered reads as "scrolled away" and gets left there. The
                // shared reading (the row's BOTTOM within slack), not the row's
                // top: for a tall newest message `minY < old + 150` still held
                // a couple of hundred points into scroll-back, so typing yanked
                // a reader who had scrolled up a little back down.
                guard FeedGeometry.isNearBottom(lastRow: f, viewportHeight: old) else { return }
                frames.resizePinDebounce?.cancel()
                // The GENTLE correction, never the cold-open loop: that loop's
                // rescue jolts to the top of loaded history to force
                // materialisation, which is right for a wedged pane and
                // catastrophic here — the composer band moves on almost every
                // keystroke (the typeahead strip opening, re-ranking and
                // closing; a draft wrapping a line), and each jolt is a
                // full-height jump under someone who is only typing.
                // And nothing at all while the feed is still unrevealed: the
                // open/restore machinery owns the offset until `settled`, and a
                // band that moves during a restore (a draft rehydrating, a
                // reply banner re-arming) used to start a bottom pin BESIDE the
                // restore — two loops scrolling to different targets, the pin
                // wiping the reader's saved anchor if it verified first.
                // settleBottomGently's own `settled` guard enforces this.
                // The decision is THIS moment's, against the old height — it
                // holds through the debounce and the loop's rounds until the
                // reader's own hands move the feed (see the loop's gate), so
                // a keystroke landing while an arrival is still settling
                // finishes that landing instead of re-reading the new, tall
                // row as "scrolled away" and leaving it behind the band.
                let decidedAt = ProcessInfo.processInfo.systemUptime
                let pin = DispatchWorkItem { settleBottomGently(proxy, decidedAt: decidedAt) }
                frames.resizePinDebounce = pin
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: pin)
            }
            // Opening a chat lands at the newest message — and STAYS there:
            // one pin isn't enough, because rows materialise with their real
            // (often taller) heights after the jump and shift the content a
            // message short. Re-pin until the frame store confirms the last
            // row is actually flush with the viewport bottom.
            .onChange(of: model.ready) { _, ready in
                guard ready else { return }
                // 🤖 A cold open had nothing to window at init. Only while
                // still unrevealed: a later ready flip narrowing the window
                // would pull rows out from above a reader.
                if !settled, windowFloor == nil {
                    windowFloor = Self.windowFloor(ids: model.feedMessages.map(\.id),
                                                   keeping: savedAnchor()?.rowID,
                                                   rows: Self.renderWindowRows)
                }
                if let anchor = savedAnchor() {
                    restoreUntilSettled(proxy, anchor)
                } else {
                    pinUntilSettled(proxy)
                }
                consumeJump(proxy)
            }
            // 🤖 The five MacAppState signals this feed answers, watched by a
            // zero-size child (FeedAppSignals) so only IT observes MacAppState
            // (see the app property). Same onChange semantics, just hosted there.
            .background(appSignals(proxy))
            // Decide from the old text size's geometry. The new row frames
            // can arrive before onChange, making a reader who was at the
            // bottom look as if they deliberately scrolled into history.
            .onChange(of: chatFontSize) { oldSize, _ in
                let nearBottom = frames.wasNearBottom(textSize: oldSize)
                    ?? FeedGeometry.isNearBottom(
                        lastRow: lastVisibleMessage.flatMap { frames.rows[$0.id] },
                        viewportHeight: frames.viewport.height)
                if nearBottom {
                    pinUntilSettled(proxy)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if frames.rows.isEmpty && lastVisibleMessage != nil { pinUntilSettled(proxy) }
                }
            }
            .onAppear {
                // The mount clock starts at the opening appear only (the view
                // is rebuilt per thread switch, so one appear = one open).
                if mountSpan == nil, !settled {
                    mountSpan = Perf.begin("feed.mount", slowMs: 500)
                }
                // Switching BACK to a thread the reader had scrolled away from
                // restores their spot instead of pinning to the bottom — the
                // anchor lives in the model cache (the view and its scroll
                // offset are rebuilt per thread; the cache survives). Hidden
                // while the restore lands (one or two verify rounds) so the
                // switch never shows the position being corrected — the jump
                // Paul reported. No anchor = the reader left at the bottom =
                // today's pin, still visible from the first frame.
                if let anchor = savedAnchor() {
                    if settled { settled = false }
                    restoreUntilSettled(proxy, anchor)
                } else {
                    pinUntilSettled(proxy)
                }
                consumeJump(proxy)
                // A Threads click made while this feed wasn't mounted (the
                // chat was showing an app's Interface) waits for this.
                consumeThreadListRequest()
            }
            // Ends the mount span one turn after the reveal commits, so the
            // revealed frame's layout is measured — cold fetch, pin/restore
            // verify rounds and all. Also the switcher's signal to drop the
            // outgoing feed it held over this beat.
            .onChange(of: settled) { _, isSettled in
                guard isSettled else { return }
                onSettled?()
                // 🤖 The top-of-history trigger is an EDGE (nearStart
                // flipping true), so a window whose rows don't reach 400pt
                // above the viewport — a tall pane, a run of one-liners —
                // would open already past it and never widen. Check once at
                // the reveal.
                if windowFloor != nil, let first = renderedFirstID,
                   let f = frames.rows[first], f.minY > -400 {
                    loadOlderAtStart(proxy)
                }
                guard let span = mountSpan else { return }
                mountSpan = nil
                let count = model.messages.count
                DispatchQueue.main.async { span.end("\(count) messages") }
            }
            // Start at the newest message before the first visible layout.
            .defaultScrollAnchor(.bottom)
            // The feed reveals only once history has folded AND the pin has
            // verifiably landed — a parked chat settles in a frame or two, a
            // cold one shows the loader; either way the reader finds it
            // already at the bottom, never mid-snap. The reveal is a hard cut
            // (no animation): with messages in hand, switching chats must
            // read as instant, not a cross-fade.
            .opacity(model.ready && settled ? 1 : 0)
            .overlay {
                if !model.ready {
                    ProgressView().controlSize(.small)
                }
            }
            // Jump-to-latest (web parity): bottom-right of the feed, shown
            // once jumpButtonVisible flips (the sentinel probe above). Sized to
            // this composer's 28pt +/send discs, not the web's 40px (its
            // composer circles ARE 40px, so 40 reads proportionate there and
            // oversized here). Insets: trailing matches bubbleRow's 10pt row
            // padding — plus the legacy scrollbar's width when one is shown
            // (scrollerInset) — so the disc's right edge sits exactly on the
            // bubbles' right edge in both scroller modes; the bottom gap
            // equals it.
            .overlay(alignment: .bottomTrailing) {
                if model.ready && settled && jumpButtonVisible {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.quaternary, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Jump to latest")
                    .help("Jump to latest") // mouse-hover tooltip (the web button's title=)
                    .padding(.trailing, 10 + scrollerInset)
                    .padding(.bottom, 10)
                    .transition(.opacity)
                }
            }
        }
    }

    // 🤖 The table transcript (Debug flag — see useTableFeed). It holds every
    // loaded row (no render window: it only draws what's on screen), keeps
    // its own follow state, and lands arrivals and jumps without the verify
    // loops. Rows are hosted in AppKit cells, outside this view's SwiftUI
    // tree, so the environment they read is handed to them here.
    // It extends beneath the frosted header and the composer (as the stack's
    // ScrollView does), resting clear of them through its content insets, so
    // messages scroll under both.
    private var tableTranscript: some View {
        let feed = stageKnown ? visibleFeedMessages : []
        // 🤖 Patched from the model's change log, not rebuilt: an arrival
        // builds ONE row key (FeedTableRows). Everything a row key reads from
        // outside its message is in the globals, so a change there rebuilds.
        let items = tableRows.update(
            count: feed.count, revision: model.feedRevision,
            changes: { model.feedChanges(since: $0) },
            globals: TableRowGlobals(chatFontSize: chatFontSize, scheme: scheme,
                                     stageWidth: stageWidth, timesReveal: timesReveal,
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
                                  chatFontSize: chatFontSize)
        // The app's intro sits above the oldest message once there's nothing
        // older to load (the stack's rule, feedRows).
        let intro = appIntro.flatMap { model.ready && (model.exhausted || feed.isEmpty) ? $0 : nil }
        let introRows = intro.map { [FeedTableItem(id: Self.introRowID, key: $0)] } ?? []
        let offset = introRows.count
        let rows = introRows + items + [FeedTableItem(id: Self.typingRowID, key: typing)]
        return GeometryReader { g in
          FeedTableView(items: rows, controller: table, layoutWidth: stageWidth,
                        topInset: g.safeAreaInsets.top, bottomInset: g.safeAreaInsets.bottom) { i in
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
        // Your own send always lands you at the newest message, as on the
        // stack (an arrival from someone else only moves a following reader,
        // which the table does itself).
        .onChange(of: lastVisibleMessage?.viewID) { _, _ in
            if lastVisibleMessage?.mine == true { table.scrollToEnd() }
        }
        .onChange(of: model.ready) { _, _ in settleTable() }
        .onChange(of: table.isSettled) { _, _ in settleTable() }
        .onAppear {
            if mountSpan == nil, !settled {
                mountSpan = Perf.begin("feed.mount", slowMs: 500)
            }
            table.onNearTop = { loadOlderInTable() }
            #if DEBUG
            Self._testTableTimes = tableTimes
            #endif
            // The row under the pointer → the hover tracker, keyed by server id
            // like MessageRowHover. A hidden pane hovers nothing (frames.
            // isActive follows isActive; this closure outlives the struct).
            let frames = frames, model = model, hover = tableHover
            table.onHoverRow = { viewID, window in
                guard frames.isActive else { return hover.pointerOverRow(nil, in: nil) }
                let id = viewID.flatMap { v in model.feedMessages.last { $0.viewID == v }?.id }
                hover.pointerOverRow(id, in: window)
            }
            settleTable()
            consumeThreadListRequest()
        }
        .background(appSignals(nil))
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

    private struct TableTimes: ViewModifier {
        let reveal: FeedTimesReveal?
        let gutter: CGFloat
        let time: String
        func body(content: Content) -> some View {
            if let reveal {
                content.modifier(TimesGutter(reveal: reveal, gutter: gutter, time: time))
            } else {
                content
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
    }

    // Row `i` of the table: the app's intro (i < 0), a message, or (past the
    // last one) the typing row.
    @ViewBuilder
    private func tableRow(_ i: Int, feed: [ChatFeedModel.Message], intro: String?) -> some View {
        if i < 0 {
            // The stack's intro, verbatim (feedRows).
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
            row(m, previous: i > 0 ? feed[i - 1] : nil, proxy: nil)
                // The stack's slow-send cue, verbatim (feedRows).
                .opacity(m.pending && m.slow ? 0.55 : 1)
                .accessibilityHint(m.pending ? (m.slow ? "Still sending" : "Sending") : "")
        } else if !model.typing.isEmpty {
            // The stack's typing row, verbatim (feedRows).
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

    // FeedRowKey plus what the stack's rows get through the environment and so
    // redraw without a key — a table cell only changes when its key does.
    private struct TableRowKey: Equatable {
        let row: FeedRowKey
        let chatFontSize: CGFloat
        let scheme: ColorScheme
    }
    private struct TableRowGlobals: Equatable {
        let chatFontSize: CGFloat
        let scheme: ColorScheme
        let stageWidth: CGFloat
        let timesReveal: CGFloat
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
        consumeJump(nil)
        if let span = mountSpan {
            mountSpan = nil
            let count = model.messages.count
            DispatchQueue.main.async { span.end("\(count) messages") }
        }
    }

    // The reader reached the oldest loaded rows: page one back. The table
    // keeps their row where it was as the page lands at the top.
    private func loadOlderInTable() {
        guard settled, isActive, model.ready, !model.exhausted, !tableLoadingOlder else { return }
        tableLoadingOlder = true
        let oldest = model.feedMessages.first?.id, loaded = model.messages.count
        Task {
            await model.loadOlder()
            tableLoadingOlder = false
            // Loaded, but nothing joined the feed (a page of thread replies):
            // the reader is still at the top, and no edge will fire again.
            if model.messages.count > loaded, model.feedMessages.first?.id == oldest {
                table.nearTopAgain()
            }
        }
    }

    private var feedAndComposer: some View {
        // 🤖 Which container lays the transcript out: the SwiftUI stack, or
        // (Debug, `defaults write <bundle id> feedEngine table`) the AppKit
        // table that replaces it (docs/feed-engine-spec.md § Migration).
        Group {
            if useTableFeed { tableTranscript } else { stackTranscript }
        }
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
        // Track the feed's window frame so the swipe monitor only claims
        // scroll events that happen over it (read lazily — see paneFrame).
        .trackingFrame(into: paneFrame)
    }

    // 🤖 The transcript's rows, split out of feedAndComposer so the stack
    // that lays them out is one decision (feedStack) rather than buried in
    // the scroll view's modifier chain.
    @ViewBuilder
    private func feedRows(_ proxy: ScrollViewProxy) -> some View {
        let _ = Self.noteFeedPass()
        // 🤖 Read once per body: under the gather theme
        // visibleFeedMessages re-filters the whole fold, and every
        // row's geometry probe asks for the last id — per-row
        // reads made each layout pass O(n²) in a long thread.
        let feed = visibleFeedMessages
        let lastFeedID = feed.last?.id
        // 🤖 Only the render window's rows (see windowFloor).
        let start = windowStart(in: feed)
        // The intro sits above the oldest message, so it waits until the
        // window has widened back to it.
        if let appIntro, model.ready, start == 0, model.exhausted || feed.isEmpty {
            Text(appIntro)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .padding(.vertical, 28)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
        }
        // The MAIN FEED list (visibleFeedMessages): the fold minus
        // thread-only replies — they live in the docked pane.
        // `previous` is read off this same list, so sender-run
        // grouping and day separators are computed over what's
        // visible: two feed bubbles with a hidden reply between
        // them in the fold still read as neighbours. Sliced AFTER
        // pairing, so the window's first row still knows its real
        // predecessor (no spurious name or day separator at the seam).
        ForEach(ChatFeedModel.Neighbours(feed)[start...]) { feedRow in
            let m = feedRow.message
            let previous = feedRow.previous
            FeedRow(key: rowKey(m, previous: previous),
                    content: { AnyView(row(m, previous: previous, proxy: proxy)) })
                .equatable()
                // 🤖 viewID, not id: the echo of our own send must not
                // rebuild (and re-fade) the bubble it confirms.
                .id(m.viewID)
                // Deleted messages implode — a quick shrink-and-
                // fade where the bubble stood.
                .transition(.opacity) // plain fade — a scale-implosion removal blanked the whole feed on inset changes
                // Geometry probe for "is this row already in view?"
                // (jump-without-scroll). Writes to the frame store,
                // never to state.
                .background(GeometryReader { g in
                    // Direct side-effect write on every layout pass —
                    // NOT `.onChange(of: CGRect)`. Observing this
                    // per-frame value fired SwiftUI's "onChange(of:
                    // CGRect) action tried to update multiple times
                    // per frame" churn (×every visible row) during a
                    // window maximise/restore (#899). The store has
                    // no @Published, so the write invalidates nothing
                    // (see FrameStore) — this keeps `rows` just as
                    // current, minus the observation.
                    let rect = g.frame(in: .named("feed"))
                    let _ = (frames.rows[m.id] = rect)
                    let _ = Self.noteProbeRun()
                    let _ = m.id == lastFeedID
                        ? frames.recordTextLayout(size: chatFontSize, lastRow: rect) : ()
                    Color.clear
                        .onDisappear { frames.rows.removeValue(forKey: m.id) }
                })
                // Optimistic send (web parity): the copy already shows
                // instantly and the confirm swaps it in place; once it's
                // gone slow (5s unconfirmed) the bubble dims, with a
                // VoiceOver cue so the delay isn't conveyed by opacity
                // alone.
                .opacity(m.pending && m.slow ? 0.55 : 1)
                .accessibilityHint(m.pending ? (m.slow ? "Still sending" : "Sending") : "")
        }
        // The web's typing bubble: three bouncing dots, them-side,
        // living IN the feed (the old composer-inset text line's
        // background clipped the bubble beneath it).
        if !model.typing.isEmpty {
            HStack(spacing: 0) {
                TypingBubble(theme: theme,
                             label: isGroup ? typingSummary(model.typing) : nil)
                Spacer(minLength: 48)
            }
            .padding(EdgeInsets(top: 8, leading: 12, bottom: 2, trailing: 12))
            .transition(.opacity)
        }
        // A fixed-height target below the last row keeps bottom
        // scrolling independent of that message's height.
        Color.clear.frame(height: 1).id(Self.bottomSentinel)
    }

    // 🤖 Which stack lays the rows out. Eager in the app (see the comment at
    // the call site); the harness can flip it to compare the lazy stack
    // under the same scenarios (FeedScaleTests) without a rebuild.
    @ViewBuilder
    private func feedStack<Rows: View>(@ViewBuilder _ rows: () -> Rows) -> some View {
        #if DEBUG
        if Self._testLazyStack {
            LazyVStack(spacing: 0) { rows() }
        } else {
            VStack(spacing: 0) { rows() }
        }
        #else
        VStack(spacing: 0) { rows() }
        #endif
    }

    private func updateJumpButtonVisible(gap: CGFloat) {
        let show = gap > Self.jumpButtonGap
        if show != jumpButtonVisible { jumpButtonVisible = show }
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

    static let bottomSentinel = "bottom-sentinel"

    // ---- per-thread scroll memory -------------------------------------------
    // The anchor is the row nearest the viewport's centre plus its fractional
    // travel — the same reference the prepend re-anchor uses — stored in the
    // model cache so it outlives this view's per-thread teardown. Captured on
    // a debounce after wheel scrolling goes quiet; cleared whenever a bottom
    // pin verifiably lands (being at the bottom IS the no-anchor state).

    private func savedAnchor() -> NativeFeedModelCache.FeedScrollAnchor? {
        guard let iid = instance?.id else { return nil }
        return app.feedScrollAnchors[iid + "|" + threadID]
    }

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

    // Read the current position out of the frame store. Near the bottom
    // (the newest row materialised by the viewport) counts as AT the bottom —
    // clearing the anchor — so a reader hovering a few points up isn't
    // "restored" away from arriving messages next time.
    private func captureAnchor() {
        // 🤖 The table keeps its reading position current itself; save it in
        // the stack's store (server ids, so a reload still finds the row).
        if useTableFeed {
            guard instance != nil, table.isSettled else { return }
            guard let a = table.readingAnchor else { return storeAnchor(nil) }
            let id = model.feedMessages.last { $0.viewID == a.id }?.id ?? a.id
            return storeAnchor(.init(rowID: id, fraction: a.fraction))
        }
        guard instance != nil, frames.viewport.height > 0, !frames.rows.isEmpty else { return }
        if FeedGeometry.isNearBottom(lastRow: lastVisibleMessage.flatMap { frames.rows[$0.id] },
                                     viewportHeight: frames.viewport.height) {
            storeAnchor(nil)
            return
        }
        // A reading of nothing (every row off-screen mid-relayout) leaves the
        // last good anchor alone rather than clearing it.
        if let ref = FeedGeometry.centreRow(rows: frames.rows,
                                            viewportHeight: frames.viewport.height) {
            storeAnchor(ref)
        }
    }

    // Put the saved anchor's row back where it was and VERIFY it landed —
    // pinUntilSettled's shape, aimed at a row instead of the bottom. Rows
    // materialise with real heights after the first jump, so one round is
    // rarely enough. A vanished anchor row (evicted history, a deleted
    // message) falls back to the ordinary bottom pin, anchor cleared.
    private func restoreUntilSettled(_ proxy: ScrollViewProxy,
                                     _ anchor: NativeFeedModelCache.FeedScrollAnchor,
                                     attempts: Int = 12, generation: Int? = nil) {
        guard model.ready else { return }
        // The reader got there first (they scrolled, or grabbed a selection,
        // while the verify rounds were still landing) — where they are now IS
        // the position, so stop correcting toward the old one. Driving implies
        // settled, so the feed is already revealed at their spot. Checked with
        // the other preconditions, BEFORE the generation bump, so a call that
        // does nothing retires nothing.
        if readerIsDriving() { return }
        // The third loop on this feed, under the same generation discipline as
        // the other two — it aims at a ROW while they aim at the bottom, so two
        // of them live at once is the worst version of the fight: an arrival
        // pin landing mid-restore scrolls to the bottom and, if it verifies
        // first, clears the reader's saved anchor on the way past.
        let gen: Int
        if let generation {
            guard generation == frames.pinGeneration else { return }
            gen = generation
        } else {
            frames.pinGeneration &+= 1
            gen = frames.pinGeneration
        }
        guard feedShows(anchor.rowID) else {
            storeAnchor(nil)
            pinUntilSettled(proxy, generation: gen)
            return
        }
        // 🤖 A row outside the render window has no frame to scroll to; widen
        // first and let the next round (a beat later) find it laid out.
        if !rowRendered(anchor.rowID) { _ = widenWindow(including: anchor.rowID) }
        proxy.scrollTo(model.viewID(for: anchor.rowID), anchor: UnitPoint(x: 0, y: anchor.fraction))
        guard attempts > 0 else {
            settled = true // close enough — reveal rather than hide forever
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard gen == frames.pinGeneration else { return }
            if let f = frames.rows[anchor.rowID], frames.viewport.height > 0 {
                let denom = frames.viewport.height - f.height
                let want = denom > 0 ? anchor.fraction * denom : 0
                if abs(f.minY - want) <= 2 {
                    settled = true
                    return
                }
            }
            restoreUntilSettled(proxy, anchor, attempts: attempts - 1, generation: gen)
        }
    }

    // A COLD feed stays invisible until the pin is verified flush — the reader
    // should find the chat already at the bottom, never watch it snap there.
    // A parked one starts settled (see init) so switching chats is instant.
    @State private var settled: Bool
    // The open's "click → usable feed" measurement, the iOS feed.mount twin:
    // begun at the opening appear, ended one turn after `settled` commits so
    // the reveal frame's layout is inside it. Same span name — the ledger
    // report digests both platforms through one seam.
    @State private var mountSpan: Perf.Span?
    // settleBottomGently's stale-size unlock — see the padding it drives on
    // the LazyVStack and the failed-verify branch of that loop. Flips between
    // 0 and a sub-point; never a visible shift.
    @State private var layoutNudge: CGFloat = 0
    #if DEBUG
    // Harness seam (LChatMacFeedTests): the next N pin verifies read as NOT
    // flush, whatever the geometry says. The measured trigger of every jolt
    // report is a first verify that fails — a row landing past the lazy
    // stack's estimate — which an idle test process cannot make happen on
    // cue (a single-pass relayout keeps the bottom anchored by itself).
    // Forcing it is what lets the harness prove which loop a revealed feed
    // runs, and what that loop does when its verify fails.
    nonisolated(unsafe) static var _testVerifyFailures = 0
    // 🤖 Harness seams for FeedScaleTests: lay the rows out in a LazyVStack
    // instead (the pre-fd890a5e stack, for side-by-side measurement), and
    // count how often the per-row geometry probe runs — a stack that keeps
    // invalidating its rows keeps running probes long after it has settled.
    nonisolated(unsafe) static var _testLazyStack = false
    nonisolated(unsafe) static var _testProbeRuns = 0
    // 🤖 The perf gates' counters (FeedPerfGateTests, docs/performance.md):
    // what a trigger made the feed DO, counted rather than timed, so a gate
    // reads the same on any machine. feedPasses = the transcript's row list
    // was rebuilt (the feed's body re-ran); rowBodies = a row's body actually
    // built (an Equatable skip costs none); gatherFilters = the gather theme
    // re-filtered the whole fold (visibleFeedMessages).
    nonisolated(unsafe) static var _testFeedPasses = 0
    nonisolated(unsafe) static var _testRowBodies = 0
    nonisolated(unsafe) static var _testGatherFilters = 0
    #endif
    private static func noteProbeRun() {
        #if DEBUG
        _testProbeRuns &+= 1
        #endif
    }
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

    // Whether the newest row is genuinely resting at the viewport bottom (a
    // tall chat pinned) or, for a chat too short to fill the viewport, fully
    // visible from the top. This replaces the bare `maxY <= viewport.height + 2`
    // verify, which ALSO matched a feed stranded ABOVE the viewport — bug #900:
    // on an open, a layout race can leave the scroll offset past the content's
    // end, every row with a NEGATIVE maxY (last row maxY ≈ -696), and
    // `-696 <= 855` "revealed" empty space beyond the last message (blank until
    // you scrolled). A genuinely-pinned last row has a POSITIVE maxY near the
    // bottom; a stranded one is negative. (The bottom safe-area inset — the
    // composer — means a pinned maxY lands SHORT of viewport.height, so we
    // can't require maxY ≈ height; "in the lower half and not below the bottom
    // edge" is the robust band for a tall chat.)
    // Reads the FEED's rows (feedMessages): a thread-only reply is the fold's
    // newest message but has no row here — keying the verify on it would
    // never settle, and the feed would stay hidden.
    private func lastRowFlush() -> Bool {
        guard let id = lastVisibleMessage?.id else { return false }
        #if DEBUG
        if Self._testVerifyFailures > 0 {
            Self._testVerifyFailures -= 1
            return false
        }
        #endif
        return FeedGeometry.lastRowIsFlush(
            last: frames.rows[id],
            first: renderedFirstID.flatMap { frames.rows[$0] },
            viewportHeight: frames.viewport.height)
    }

    // The GENTLE bottom correction: the feed is revealed, its rows are on
    // screen, and something moved the newest row off the bottom edge — the
    // composer band grew (a staged photo, a reply banner arming, the
    // typeahead strip, a draft wrapping a line), a message landed, a Text
    // Size change re-laid every row. All that is owed is "put the newest
    // message back against the bottom edge": a pin and, if the content
    // settles a little differently, at most a couple more. This is the ONLY
    // loop that moves a revealed feed — pinUntilSettled hands every revealed,
    // materialised call here at its entry (see it): that loop's rescue
    // scrolls to the TOP of loaded history to force a dematerialised stack to
    // lay out, which is the right medicine for a hidden or wedged pane and, on
    // a revealed one, a full-height jump for nothing. It also never touches
    // `settled` — this is a correction, not a reveal.
    //
    // A failed verify gets a LAYOUT NUDGE, not another bare pin. Measured
    // off-screen (2026-09-02, the probe recipe in FeedGeometry's doc): when a
    // row materialises taller than the lazy stack estimated, the stack's
    // reported content size goes stale, and every further scrollTo(sentinel)
    // — plain, animated, or aimed at the row itself — clamps to the old end:
    // a no-op, zero layout passes. A sub-point change to the column's own
    // padding re-measures it, and the bottom-anchored scroll view then
    // re-clamps the row flush by itself; one more pin lands it exactly. That
    // is everything the heavy loop's jolt was buying, without the jolt.
    //
    // `decidedAt` is when the CALLER read the reader as at the bottom: the
    // arrival handler against the previous newest row, the band-resize
    // handler against the old height, the unfurl hook before the card grew
    // the row. The decision holds until the reader's own hands move the feed
    // (an input stamped after it), because the row that just landed can sit a
    // whole bubble below the fold (materialised past its estimate) and a live
    // reading would misread that as "scrolled away" and abandon it there.
    // Once they HAVE moved it, live geometry decides instead: the newest row
    // still within slack of the bottom (they nudged the feed and came back)
    // and the correction proceeds; out of reach and they are left where they
    // are. Either reading suffices — so a keystroke's band-resize loop taking
    // the generation from an arrival's loop mid-landing inherits the same
    // answer, rather than re-reading a tall new row as "scrolled away" and
    // stranding it behind the band.
    //
    // Six rounds — three fast, then three patient (~1.1s in all). Running out
    // simply STOPS: the pane is revealed and the worst case is the newest
    // message sitting a little behind the band until the next trigger. Only a
    // WEDGE escalates, and a wedge has nothing on screen to disturb.
    private func settleBottomGently(_ proxy: ScrollViewProxy, decidedAt: TimeInterval,
                                    attempts: Int = 6, generation: Int? = nil) {
        // `settled` is a HARD precondition, and it is checked BEFORE taking a
        // generation: taking one retires any pin loop in flight, and this
        // function never reveals — so entering it unrevealed would retire the
        // loop that was going to reveal and leave the pane hidden. Preconditions
        // first, side effect second.
        guard settled, model.ready, let last = lastVisibleMessage else { return }
        // 🤖 The loop follows the ROW (viewID): our own send's echo swaps
        // `id` mid-loop and must not read as a new newest message.
        let id = last.id, row = last.viewID
        // The newest correction wins and older ones stand down, so keystroke
        // after keystroke can't stack loops that fight each other.
        let gen: Int
        if let generation {
            guard generation == frames.pinGeneration else { return }
            gen = generation
        } else {
            frames.pinGeneration &+= 1
            gen = frames.pinGeneration
        }
        // A WEDGE is not a gentle problem. With no rows materialised,
        // scrollTo(sentinel) computes against nothing every round (see
        // pinUntilSettled) — only the full loop's rescue gets the offset back,
        // and with a blank pane there is nothing on screen for it to disturb.
        // Hand the generation AND the remaining budget over rather than
        // spending a round of no-op pins and leaving the feed blank until the
        // next arrival: the two loops can hand a flapping wedge back and
        // forth, and the budget going with it is what keeps that bounded.
        guard !feedIsWedged() else {
            return pinUntilSettled(proxy, attempts: attempts, generation: gen)
        }
        // Is the reader still AT the bottom? Their hands have not moved the
        // feed since the caller decided, or the newest row is live within
        // slack of the bottom — either suffices (see above).
        guard frames.lastInputAt <= decidedAt
                || FeedGeometry.isNearBottom(lastRow: frames.rows[id],
                                             viewportHeight: frames.viewport.height) else { return }
        // Never under the reader's hands — but hold the correction rather than
        // losing it: a trackpad fling keeps `driving` true through its whole
        // momentum tail, and dropping outright left the newest message behind
        // the band until something else happened to re-pin.
        guard !readerIsDriving() else {
            guard attempts > 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                settleBottomGently(proxy, decidedAt: decidedAt, attempts: attempts - 1,
                                   generation: gen)
            }
            return
        }
        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
        guard attempts > 1 else { return }
        // Fast while the band is settling, then patient: content still
        // reflowing (a card finishing layout in the newest message) wants time,
        // not more pins.
        let delay = attempts > 4 ? 0.05 : 0.3
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard gen == frames.pinGeneration, lastVisibleMessage?.viewID == row else { return }
            if lastRowFlush() {
                // A verified bottom IS the no-anchor state (the heavy loop's
                // rule too): the next open of this chat lands at the newest,
                // not back at a spot the reader has since left.
                storeAnchor(nil)
                return
            }
            // Not flush — unlock the stale content size (see above), and pin
            // again a beat later, once the re-measure has run: a pin issued in
            // the same turn as the nudge still computes against the old size.
            layoutNudge = layoutNudge == 0 ? 0.01 : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard gen == frames.pinGeneration else { return }
                settleBottomGently(proxy, decidedAt: decidedAt, attempts: attempts - 1,
                                   generation: gen)
            }
        }
    }

    // Pin to the bottom sentinel and VERIFY it landed: the frame store knows
    // where the last row actually is, so re-pin (a few frames apart) until its
    // bottom sits at the viewport's bottom or the attempts run out. Bails if
    // the last message changes underneath (the chat moved on).
    //
    // THE RULE THIS FILE LIVES BY: a revealed feed with rows on screen is
    // never this loop's to move. Every trigger that wants the newest row back
    // at the bottom enters here, and the entry is the ONE place that decides
    // which loop runs — so no call site can reach the rescue below on a
    // visible pane, whatever it was reacting to (an arrival, an own send, a
    // Text Size change, a band resize, a re-appear). Before this the choice
    // was made per call site, and every report was a site that still chose
    // wrong. James, 2026-09-03: "typing that message scrolled me all the way
    // back up here" — this loop entered on a visible pane, its first failed
    // verify, the jolt to the top of loaded history; then a keystroke's
    // band-resize loop took the generation at the top, read the newest row as
    // out of reach, and left the feed there.
    //
    // The WEDGE needs more than retries: after a send, the composer-inset
    // shrink can clamp the scroll offset past the content's end with ZERO rows
    // materialised — and against a fully dematerialised lazy stack, the same
    // scrollTo(bottom) computes against nothing every round (the blank-feed
    // bug's stubborn form). When a verify round finds that state, get the
    // offset back into range (rescueStrandedOffset — a jolt to the FIRST
    // message only while nobody can see it) then resume pinning to the
    // bottom. And never give up while genuinely wedged: park and retry on a
    // slower cadence (bounded) instead of leaving a blank pane until the next
    // arrival.
    private func pinUntilSettled(_ proxy: ScrollViewProxy, attempts: Int = 12,
                                 rescues: Int = 4, waits: Int = 12,
                                 wedgeNudged: Bool = false,
                                 generation: Int? = nil) {
        guard model.ready else { return } // the ready flip re-enters
        // A fresh pin supersedes whatever was still in flight: these loops span
        // many runloop turns, so without this a resize, an arrival and a
        // reveal each ran their own — three scrollTo streams, from three
        // different rounds of geometry, on one feed. Taken after the `ready`
        // guard, so a call that does nothing retires nothing.
        let gen: Int
        if let generation {
            guard generation == frames.pinGeneration else { return }
            gen = generation
        } else {
            frames.pinGeneration &+= 1
            gen = frames.pinGeneration
        }
        // The rule (above): revealed with rows on screen → the gentle loop,
        // under this generation, decided now (the caller has just read the
        // reader as at the bottom), with this loop's remaining budget so the
        // two loops handing a flapping wedge back and forth stay bounded.
        if settled, !feedIsWedged() {
            settleBottomGently(proxy, decidedAt: ProcessInfo.processInfo.systemUptime,
                               attempts: min(attempts, 6), generation: gen)
            return
        }
        // Never pull the offset out from under a live scroll or selection
        // drag: the pin lands mid-gesture, the content jumps, and a drag that
        // was selecting text ends up scrolling instead. Wait for the reader's
        // hands to come off (bounded — a stuck `dragging` must not wedge the
        // feed blank forever) and pin then. A WEDGED feed is exempt: there is
        // nothing on screen to be reading.
        if readerIsDriving(), !feedIsWedged(), waits > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                pinUntilSettled(proxy, attempts: attempts, rescues: rescues, waits: waits - 1,
                                wedgeNudged: wedgeNudged, generation: gen)
            }
            return
        }
        // 🤖 Followed by viewID — see settleBottomGently.
        guard let row = lastVisibleMessage?.viewID else {
            settled = true // nothing to pin (empty chat)
            return
        }
        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
        guard attempts > 0 else {
            // Out of fast retries. If the newest row is genuinely at the
            // bottom, reveal. Otherwise the feed is still stranded (rows above/
            // below the viewport, or none materialised) — rescue the offset
            // and retry on a slower cadence (bounded by `rescues`) rather than
            // revealing a blank pane.
            if rescues > 0, !lastRowFlush(), lastVisibleMessage != nil {
                let nudged = rescueStrandedOffset(proxy, wedgeNudged: wedgeNudged)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    pinUntilSettled(proxy, attempts: 6, rescues: rescues - 1, waits: waits,
                                    wedgeNudged: nudged, generation: gen)
                }
            } else {
                settled = true // flush, or out of rescues — reveal rather than hide forever
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard gen == frames.pinGeneration else { return }
            guard lastVisibleMessage?.viewID == row else {
                settled = true
                return
            }
            if lastRowFlush() {
                settled = true // genuinely pinned to the bottom — reveal
                // A verified bottom IS the no-anchor state: an own-send (or
                // arrival) pin that yanked a scrolled-back reader down makes
                // any saved anchor stale — the next open should land here,
                // at the newest, not back at the old spot.
                storeAnchor(nil)
                // Flush NOW isn't flush in a beat: a send clears the staged
                // strip a moment after this verify passes, the composer inset
                // shrinks, and the content shifts under the satisfied pin —
                // an image bubble lands below the fold (Paul's screenshot).
                // Confirm the pin HELD; if it slipped either way (pushed below
                // OR stranded above), keep pinning — through the entry, which
                // now finds a revealed feed and runs the gentle loop.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    guard gen == frames.pinGeneration,
                          lastVisibleMessage?.viewID == row, !lastRowFlush() else { return }
                    pinUntilSettled(proxy, attempts: max(attempts - 1, 2), rescues: rescues,
                                    waits: waits, wedgeNudged: wedgeNudged, generation: gen)
                }
                return
            }
            // Not flush: the offset is stranded — rows above/below the viewport
            // (the #900 blank: rows materialised but all with negative maxY), or
            // none materialised. scrollTo(sentinel) can't pull a past-the-end
            // offset back on its own, so rescue it (see rescueStrandedOffset)
            // THEN — a beat later, so the rescue actually takes — re-pin the
            // bottom. Recursing with no gap lets the same estimated-height
            // overshoot recur every round, which is what made the stranded
            // open sit blank for ~a second before the slow rescue path
            // finally landed it. (Previously gated on frames.rows.isEmpty, so
            // a stranded-but-materialised feed never recovered at all.)
            let nudged = rescueStrandedOffset(proxy, wedgeNudged: wedgeNudged)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                pinUntilSettled(proxy, attempts: attempts - 1, rescues: rescues, waits: waits,
                                wedgeNudged: nudged, generation: gen)
            }
        }
    }

    // The heavy loop's cure for a stranded offset — a verify that found the
    // newest row off the fold: rows materialised past their estimates, the
    // #900 offset past the content's end, or nothing materialised at all.
    // Which cure depends on what is on screen; returns whether a wedge has now
    // had its nudge.
    // - HIDDEN pane (the opening pin, a restore's fallback): scroll to the
    //   FIRST message. The top of loaded history is a real, materialised
    //   anchor — the jump forces a valid offset and real row heights — and
    //   nobody sees it.
    // - REVEALED, rows on screen: the LAYOUT NUDGE, never the jolt (see
    //   settleBottomGently — measured, it is everything the jolt was buying).
    //   This branch exists because a wedge can un-wedge mid-loop: the loop was
    //   entered blank, a round materialised rows, and the next failed verify
    //   must not jolt a pane that is now showing messages.
    // - REVEALED and WEDGED (blank — no row materialised, the offset outlived
    //   a content shrink): the nudge first, since a stale content size is the
    //   same disease and re-measuring lets the scroll view re-clamp; and if
    //   the pane is STILL blank a round later, the jolt — there is nothing on
    //   screen to disturb, and a blank pane until the next arrival is worse
    //   than a flash of history.
    private func rescueStrandedOffset(_ proxy: ScrollViewProxy, wedgeNudged: Bool) -> Bool {
        let wedged = feedIsWedged()
        if !settled || (wedged && wedgeNudged) {
            if let first = renderedFirstID {
                proxy.scrollTo(model.viewID(for: first), anchor: .top)
            }
            return wedgeNudged
        }
        layoutNudge = layoutNudge == 0 ? 0.01 : 0
        return wedgeNudged || wedged
    }

    // Messages' two-finger reveal: horizontal-dominant scrolls over the feed
    // drag the time gutter open (swipe left) or closed (swipe right),
    // snapping at release; vertical scrolling passes through untouched. A
    // local event monitor rather than an overlay view — an NSView in the way
    // would have to fight the scroll view for every vertical event too.
    private func installSwipeMonitor() {
        let frames = frames
        swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // Hidden panes (opacity 0 in RootView's ZStack) share this frame —
            // only the on-screen pane may claim the swipe.
            guard frames.isActive,
                  let window = event.window,
                  window === paneFrame.window,
                  let content = window.contentView else { return event }
            // Window coords are bottom-left; SwiftUI's .global is top-left.
            let p = event.locationInWindow
            let point = CGPoint(x: p.x, y: content.bounds.height - p.y)
            guard paneFrame.rect.contains(point) else { return event }

            // Any scroll over this pane captures the position: throttled
            // DURING the scroll (so a switch right after a fling still has a
            // near-current anchor — the trailing capture alone lost that
            // race), plus a trailing debounce for the exact resting spot.
            let now = ProcessInfo.processInfo.systemUptime
            noteReaderInput(at: now)
            if now - frames.lastCaptureAt > 0.15 {
                frames.lastCaptureAt = now
                captureAnchor()
            }
            frames.anchorDebounce?.cancel()
            let capture = DispatchWorkItem { captureAnchor() }
            frames.anchorDebounce = capture
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: capture)

            // The release event arrives with ZERO deltas, so it must be
            // handled before any horizontal-dominance check — that guard
            // silently ate it and the gutter froze wherever it was left.
            if event.phase == .ended || event.phase == .cancelled {
                guard draggingTimes else { return event }
                draggingTimes = false
                // Spring-loaded release: settle open or shut with a gentle bounce.
                withAnimation(.spring(response: 0.35, dampingFraction: 0.65)) {
                    setTimes(timesAmount > Self.timeGutter / 2 ? Self.timeGutter : 0)
                }
                return nil
            }
            // Momentum after a horizontal fling: swallow it so the feed
            // doesn't sideways-scroll, but don't keep dragging the gutter.
            if event.momentumPhase != [] {
                return abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? nil : event
            }
            guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return event }

            // Natural scrolling: fingers left → negative deltaX → reveal grows.
            draggingTimes = true
            setTimes(min(Self.timeGutter, max(0, timesAmount - event.scrollingDeltaX)))
            return nil // consumed
        }
    }

    // Selecting text is the other way the reader moves this feed: a drag near
    // the pane's edge autoscrolls it, and AppKit does that WITHOUT scroll
    // events, so the swipe monitor never sees it. This monitor only watches
    // (every event passes through untouched) — it exists so the scroll loops
    // know a drag is live and hold off, and so the centre reading stays
    // current through an autoscroll.
    private func installDragMonitor() {
        let frames = frames
        dragMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { event in
            // The mouse-up ends the drag wherever it happens — a selection
            // routinely finishes outside the pane it started in — so it is
            // cleared before the pane test, never after it.
            if event.type == .leftMouseUp { frames.dragging = false; return event }
            guard frames.isActive,
                  let window = event.window,
                  window === paneFrame.window,
                  let content = window.contentView else { return event }
            let p = event.locationInWindow
            let point = CGPoint(x: p.x, y: content.bounds.height - p.y)
            guard paneFrame.rect.contains(point) else { return event }
            if event.type == .leftMouseDown { frames.dragging = true }
            noteReaderInput(at: ProcessInfo.processInfo.systemUptime)
            return event
        }
    }

    // One stamp + one fresh reading, from whichever monitor saw the input.
    private func noteReaderInput(at now: TimeInterval) {
        frames.lastInputAt = now
        refreshCentreRef()
    }

    // Re-read where the reader is looking. A reading of nothing (mid-relayout,
    // no row fully on screen) keeps the last good one rather than blanking it.
    private func refreshCentreRef() {
        if let ref = FeedGeometry.centreRow(rows: frames.rows,
                                            viewportHeight: frames.viewport.height) {
            frames.centreRef = ref
        }
    }

    // True while the reader is working the feed — a scroll or a drag in the
    // last beat. Every loop below that moves the offset defers to it.
    // Only once the feed is SETTLED (on screen, and the reader's): while it's
    // still hidden behind the opening pin, nothing they do is aimed at it.
    private func readerIsDriving() -> Bool {
        guard settled else { return false }
        if frames.dragging {
            // Trust the hardware over our own bookkeeping: a mouse-up can be
            // swallowed (a menu, a drag ending in another app), and a stuck
            // "dragging" would hold the feed's own corrections off forever.
            if NSEvent.pressedMouseButtons & 1 != 0 { return true }
            frames.dragging = false
        }
        return ProcessInfo.processInfo.systemUptime - frames.lastInputAt < 0.25
    }

    // A blank pane — the offset outlived a content shrink, no row materialised
    // — always wins the offset back: there is nothing on screen for the reader
    // to be reading, so the rescue runs whatever their hands are doing.
    private func feedIsWedged() -> Bool {
        frames.rows.isEmpty && lastVisibleMessage != nil
    }

    // Bubble row with run-grouping, mirroring the web feed: the sender name
    // shows once per run (groups only), and bubbles inside a run sit tighter
    // than bubbles that start one.
    // One Equatable key per feed row. SwiftUI can't prove our rows unchanged
    // on its own — each body pass hands MessageBubble ~nine fresh closures —
    // so ANY model tick (someone typing, a sender name arriving, status
    // flips) re-ran every visible bubble's body: seconds of main-thread
    // render work around activation (issue #1071, the "hangs when I load
    // in" bug; ClickLab wedge samples fingerprinted bubbleRow/MessageBubble).
    // FeedRow compares THIS key instead and skips the body when nothing the
    // row draws has changed.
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
        let timesReveal: CGFloat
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

    private struct FeedRow: View, Equatable {
        let key: FeedRowKey
        // A CLOSURE, not an eager AnyView: building the row value (bubble +
        // nine closures + actions) per pass costs real time at -Onone even
        // when == then skips the body — lazy content means a skipped row
        // constructs nothing at all.
        let content: () -> AnyView
        static func == (a: Self, b: Self) -> Bool { a.key == b.key }
        var body: some View {
            NativeFeedView.noteRowBody()
            return content()
        }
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
                          stageWidth: stageWidth, timesReveal: timesReveal,
                          downloadingID: ownsDownload ? videoDownload?.id : nil,
                          downloadingProgress: ownsDownload ? videoDownload?.progress : nil,
                          danceTick: m.id == danceID ? danceTick : nil)
    }

    @ViewBuilder
    private func row(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?,
                     proxy: ScrollViewProxy?) -> some View {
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
            bubbleRow(m, previous: previous, proxy: proxy)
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
    private func bubbleRow(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?,
                           proxy: ScrollViewProxy?) -> some View {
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
                          onJump: { target in jump(to: target, proxy: proxy) },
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
                          unfurl: { url in
                              let card = await model.unfurl(url)
                              // The link card loads AFTER the send pin ran and
                              // grows the bubble below the viewport — if this
                              // is the last row and the reader is at the
                              // bottom, re-pin so the posted link stays
                              // visible (verified, like every other pin).
                              if let proxy, card != nil, m.id == lastVisibleMessage?.id,
                                 FeedGeometry.isNearBottom(lastRow: frames.rows[m.id],
                                                           viewportHeight: frames.viewport.height) {
                                  // Gentle, not the cold-open loop: a card
                                  // growing one bubble is incremental content
                                  // on a feed that is already revealed, and the
                                  // heavy loop's jolt to the top of history is
                                  // far too big an instrument for it (#1502).
                                  // The gate is decided HERE, against the row
                                  // before the card lands in it: re-read after
                                  // the growth, a tall card put the row past
                                  // the live gate's slack and the correction
                                  // gave up — the link sat behind the band.
                                  let at = ProcessInfo.processInfo.systemUptime
                                  DispatchQueue.main.async {
                                      settleBottomGently(proxy, decidedAt: at)
                                  }
                              }
                              return card
                          },
                          // 🤖 A resolved card renders synchronously, so the
                          // table's off-screen measure (where .task never
                          // runs) includes it, and the stack shows it at once.
                          peekUnfurl: { model.cachedUnfurl($0) },
                          onYouTube: { videoID, start, frame in
                              app.youtubeLightbox = YouTubeLightboxItem(videoID: videoID, start: start,
                                                                        sourceFrame: frame)
                          })
                // Reclaim timestamp space when hidden, including in narrow
                // app splits. Keep revealed times clear of the message text.
                .frame(width: max(0, stageWidth - timesReveal),
                       alignment: m.mine && !theme.transcript ? .trailing : .leading)
                .offset(x: m.mine && !theme.transcript ? -timesReveal : 0)
            if !m.mine || theme.transcript { Spacer(minLength: 0) }
        }
        // Times occupy the trailing space released by the narrower bubble.
        .overlay(alignment: .trailing) {
            if timesReveal > 0 {
                Text(chatTime(m.at))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: (Self.timeGutter - timesReveal) * 0.6)
                    .opacity(timesReveal / Self.timeGutter)
            }
        }
        // 🤖 The table's gutter (no-op on the stack, whose timesReveal above
        // does it by narrowing the row).
        .modifier(TableTimes(reveal: useTableFeed ? tableTimes : nil,
                             gutter: Self.timeGutter, time: chatTime(m.at)))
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

    // Materialised (an unrealised row has no catcher to pop a menu from) and
    // wholly inside the viewport, so the menu hangs off a bubble the reader
    // can see.
    private func rowOnScreen(_ id: Int64) -> Bool {
        guard let f = frames.rows[id] else { return false }
        return f.minY >= 0 && f.maxY <= frames.viewport.height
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
        // it landed (dropTarget(at:)) — read lazily, like paneFrame.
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
            actions.timesShown = timesShown
            if useTableFeed {
                let reveal = tableTimes
                actions.timesShownLive = { reveal.amount > 0 }
            }
            actions.onToggleTimes = {
                withAnimation(.easeOut(duration: 0.25)) {
                    setTimes(timesShown ? 0 : Self.timeGutter)
                }
            }
        }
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
    private func consumeJump(_ proxy: ScrollViewProxy?) {
        guard let j = app.nativeJump, j.thread == threadID, model.ready else { return }
        app.nativeJump = nil
        jump(to: j.message, proxy: proxy)
    }

    private func jump(to id: Int64, proxy: ScrollViewProxy?) {
        guard let target = model.messages.first(where: { $0.id == id }) else {
            // Not loaded at all — older than the page we hold. Page back for
            // it rather than doing nothing: this is the ordinary case for the
            // quote card above a plain reply on a cold-opened chat.
            reveal(id, proxy: proxy)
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
        // 🤖 The table holds every loaded row and knows where each one is:
        // no window to widen, no frame to wait for. Land it, then wave.
        guard let proxy else {
            // Already fully in view? Don't yank the feed — just wave where it
            // stands. Otherwise land near the top with the stack's headroom
            // for the wave, then wave once the scroll has landed.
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
            return
        }
        // 🤖 Loaded but outside the render window: widen to take it in, then
        // land on it once those rows have laid out (no frame, no scrollTo).
        if !rowRendered(id) {
            _ = widenWindow(including: id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { jump(to: id, proxy: proxy) }
            return
        }
        // Already fully in view (with a little headroom for the wave)? Don't
        // yank the feed around — just wave where it stands.
        if let f = frames.rows[id], f.minY >= 12, f.maxY <= frames.viewport.height - 4 {
            danceID = id
            danceTick += 1
            return
        }
        // Not visible: scroll it near the top, leaving headroom above so the
        // wave's tiptoe stretch + wag never clip at the viewport edge.
        withAnimation { proxy.scrollTo(model.viewID(for: id), anchor: UnitPoint(x: 0, y: 0.06)) }
        // Let the scroll land first, then dance.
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
    private func reveal(_ id: Int64, proxy: ScrollViewProxy?) {
        guard revealing == nil, id > 0 else { return }
        revealing = id
        showFeedNote("Looking for that message…", sticky: true) // the outcome replaces it
        Task {
            let reach = await model.pageBack(to: id)
            revealing = nil
            showFeedNote(ChatFeedModel.jumpReachNote(reach))
            guard reach == .found, model.messages.contains(where: { $0.id == id }) else { return }
            try? await Task.sleep(nanoseconds: 150_000_000) // let the prepended rows land
            jump(to: id, proxy: proxy)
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

// Attachments staged on the draft: picked → uploading (spinner) → ready.
// Several can ride one message, like the web's pending list. File scope:
// NativeFeedView owns the upload pipeline that fills these; MessageComposerBar
// renders them as chips.
struct Staged: Identifiable {
    let id = UUID()
    let name: String
    let isImage: Bool
    var preview: PlatformImage? // image picks show a real thumbnail (web-style)
    var progress = 0.0          // request-body bytes sent, 0…1
    var attachment: Attachment? // nil while the encrypt+upload is in flight
}

// The chat composer as ONE instantiable view — extracted from NativeFeedView
// so the docked reply-thread pane can mount a SECOND composer, with its own
// draft and typeahead, beside the main bar. The bar owns only what is
// genuinely composer-internal (caret, measured field height, the typeahead);
// everything code outside the composer reaches — the draft (startEdit writes
// it), focus (pane switches claim/release it), reply/edit staging (thread
// open/close, ⌘R), the staged uploads (the window drop zone feeds them), the
// command host — stays with the container and arrives as bindings/values/
// closures, so a second instance is just a second container state set.
//
// The two presentation knobs (the thread-pane spec §6):
// - fixedReply: nil = the MAIN bar — user-armed reply/edit banners. Non-nil =
//   a pane bar: the reply target derives fresh at send time (inside the
//   container's onSend), so no reply banner and no cancel-✕ render here.
// - allowCommands: false = no slash-command typeahead — "/" text sends
//   verbatim (the container's onSend skips command routing and passes no
//   panel). @mention and :emoji: completion still work.
struct MessageComposerBar<Panel: View>: View {
    let model: ChatFeedModel
    let theme: ChatTheme
    let fixedReply: (() -> ReplyRef?)?
    let allowCommands: Bool
    let placeholder: String
    // The container's pane-visibility + reveal gates the focus handlers key
    // off — every opened instance's pane stays mounted hidden (RootView's
    // ZStack), so only the on-screen bar may claim first responder.
    let isActive: Bool
    // …and which bar takes the caret when the APP comes forward, which is not
    // the same question: with a thread pane open the channel bar stands down
    // from claiming on open/reveal (isActive false — the pane owns the caret
    // there), yet regaining the app must still land in the CHANNEL's box, not
    // the thread's (Paul, 2026-08-29). Exactly one bar per screen says true.
    let focusOnActivate: Bool
    let settled: Bool
    let formatAsYouType: Bool
    @AppStorage(EmojiSkinTone.preferenceKey) private var emojiSkinTone = EmojiSkinTone.standard.rawValue
    // Typeahead inputs (the web shell.js typeaheadItems' arguments).
    let roster: [RosterEntry]
    let myUserId: String
    let hasBot: Bool
    let appCommands: [(name: String, desc: String)]
    let hostRows: [CommandRow]
    let mentionAvatar: (String) -> AvatarSource?
    // Container-owned composer state (written from outside the bar — see the
    // header comment).
    @Binding var draft: String
    @Binding var composerFocused: Bool
    // Programmatic edits (typeahead splice, panel inserts) act on the view via
    // the controller, so the caret survives them. Container-held: the command
    // host's sink inserts through it.
    let controller: MacComposerController
    let staged: [Staged]
    let sendQueued: Bool
    let replyTo: ReplyRef?
    let editingID: Int64?
    let routeNotice: String?
    let busyText: String?
    // Actions the container supplies — the send path, the staging pipeline
    // and the command host stay with it (they reach thread/instance state).
    let onSend: () -> Void
    let onPickFiles: (() -> Void)?      // nil hides the "+" (default-command threads)
    let onUnstage: (Staged) -> Void
    let onCancelReply: () -> Void
    let onCancelEdit: () -> Void
    let onDraftChanged: (String) -> Void // typing beat + "/" host pre-warm
    let onEscapeFallback: () -> Bool     // the container's next Escape layer (command panel)
    // Whether THIS bar's banner ✕ carries the Escape key equivalent
    // (.cancelAction). Two bars can show banners at once (channel + docked
    // pane), and two cancelAction buttons would race on AppKit's
    // key-equivalent walk — so the container hands the key to exactly one:
    // the bar whose field has focus, the channel bar when focus is in
    // neither (today's single-bar behaviour).
    let ownsCancelKey: Bool
    // ↑ on an empty draft edits the latest editable message in THIS bar's
    // SCOPE — the channel feed, or the docked pane's thread — so the
    // container finds it and stages the edit; returns whether it did.
    let onEditLatest: () -> Bool
    let onStagePaste: ((NSPasteboard) -> Bool)?
    let onStageDrop: ((NSPasteboard) -> Bool)?
    // The container's command-panel slot, between the typeahead and the
    // banners (the main bar mounts the command-host webview here; a
    // commands-off bar passes an EmptyView).
    let panel: Panel

    // ---- bar-owned state ----------------------------------------------------
    // The caret as a UTF-16 offset into `draft` — real caret tracking for the
    // typeahead (the old TextField could only assume caret-at-end).
    @State private var composerCaret = 0
    // The field's measured height (1–9 lines), pushed by the field on every
    // content/width/font change — SwiftUI never re-asks a representable.
    @State private var composerHeight: CGFloat = 22
    // The active typeahead: the token under the caret + its ranked candidates.
    @State private var taToken: ComposerToken?
    @State private var taItems: [TypeaheadItem] = []
    @State private var taIndex = 0

    @EnvironmentObject private var app: MacAppState
    @Environment(\.chatFontSize) private var chatFontSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            panel
            if fixedReply == nil, let replyTo {
                composerBanner("Replying to \(replyTo.name ?? "")",
                               detail: replyTo.snippet,
                               cancelLabel: "Cancel reply") { onCancelReply() }
            }
            if editingID != nil {
                composerBanner("Editing message", detail: nil,
                               cancelLabel: "Cancel edit") { onCancelEdit() }
            }
            VStack(spacing: 0) {
                // A default command's push-back ("when should I remind you?")
                // — inline above the composer, occupying layout, never floating.
                if let routeNotice {
                    Text(routeNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }
                composerRow
                // Transient feedback only (downloads, upload errors) — no
                // permanent status line.
                if let busyText {
                    Text(busyText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(4)
                }
            }
            .frame(maxWidth: .infinity)
            // iMessage-style: a within-window frost (FrostedBand) — matches the
            // chat stream's surface exactly at rest (blurring the same window
            // background it sits on) while messages scrolling underneath ghost
            // through the glass. Only the input row wears it — the typeahead/
            // banners above stay transparent floaters.
            .background(FrostedBand())
        }
        // The typeahead is a drop-UP that OVERLAYS the feed, never a row in
        // this stack. This whole VStack is the bottom safeAreaInset's content,
        // which SHRINKS the feed's scroll view — and the strip is one row per
        // candidate, re-ranked on every keystroke, so `/t` → `/th` → `/thr`
        // moved the entire transcript a row at a time as the list narrowed.
        // Transparent was not enough: transparent still occupies layout.
        // Web parity — style.css `.typeahead` is absolutely positioned against
        // `.composer-float`, a zero-height anchor at the top of the composer
        // stack, for exactly this reason. (The staged-attachment strip stays in
        // flow on purpose, on both platforms: floating THAT covered tappable
        // things at the feed's bottom edge.)
        //
        // The alignment-guide flip is the whole trick: aligned `.top`, the
        // overlay reports its own BOTTOM as its top edge, so it sits directly
        // above the band and rises with it — a reply banner arming or a photo
        // staging pushes the strip up, with no height measured anywhere.
        // .topLEADING, and the width claimed explicitly: measured off-screen, a
        // plain `.top` overlay centres its child on the band and lets it take
        // its ideal width, where the in-flow VStack (alignment: .leading) gave
        // it the full width, left-aligned. Without both of these the card
        // floats centred and narrow instead of tracking the composer's edges.
        .overlay(alignment: .topLeading) {
            // The guide flip MUST sit outside the conditional. Measured
            // off-screen: a guide set on a view INSIDE an `if` never reaches
            // the overlay — the overlay aligns the _ConditionalContent
            // container and reads its default `.top`, so the card was laid out
            // with its top on the band's top and ran down over the composer
            // and off the bottom of the window. Outside the `if` it shifts by
            // the card's full height (measured: 360…458 vs 262…360 for a 98pt
            // card over a band at 360…400).
            typeaheadDropUp
                .alignmentGuide(.top) { $0[.bottom] }
        }
        .onChange(of: draft) { _, text in
            refreshTypeahead()
            onDraftChanged(text)
        }
        // Caret moves (clicks / arrows) can enter or leave a token with the
        // text unchanged — re-check, like the web composer's keyup handler.
        .onChange(of: composerCaret) { _, _ in refreshTypeahead() }
        // The thread's live command rows landing re-ranks an open "/" menu —
        // this stands in for the direct refreshTypeahead() the container's
        // command-host sink used to make when the state all lived together.
        .onChange(of: emojiSkinTone) { _, _ in refreshTypeahead() }
        .onChange(of: hostRows) { _, _ in refreshTypeahead() }
    }

    // The token under the REAL caret (MacComposerField tracks it). The field
    // reports UTF-16, the tokenizer speaks Characters — convert at the
    // boundary, exactly as the iOS screens do.
    // The typeahead card, or nothing. Split out so the drop-up's alignment
    // guide can be applied OUTSIDE this conditional (see the overlay above).
    @ViewBuilder private var typeaheadDropUp: some View {
        if !taItems.isEmpty, let token = taToken {
            TypeaheadStrip(items: taItems, selected: taIndex,
                           mentionAvatar: mentionAvatar) { pick($0, token: token) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
        }
    }

    private func refreshTypeahead() {
        let utf16 = min(max(composerCaret, 0), draft.utf16.count)
        let idx = String.Index(utf16Offset: utf16, in: draft)
        let charCaret = draft.distance(from: draft.startIndex, to: idx)
        taToken = composerToken(draft, caret: charCaret)
        // A commands-off bar never menus a "/" draft — the text sends
        // verbatim, matching the web pane composer (cfg.commands:false).
        if !allowCommands, taToken?.kind == .command { taToken = nil }
        taItems = taToken.map {
            typeaheadItems($0, roster: roster, myUserId: myUserId, hasBot: hasBot,
                           appCommands: appCommands, displayNames: model.senderNames,
                           rows: hostRows)
        } ?? []
        taIndex = 0
    }

    // Accept a candidate: splice it over the token (trigger → caret), exactly
    // like the web's acceptTypeahead.
    private func pick(_ item: TypeaheadItem, token: ComposerToken) {
        // Splice trigger → caret, PRESERVING the tail after the caret (the old
        // TextField assumed caret-at-end and dropped it). Characters → UTF-16
        // at the boundary; the field edits itself via the controller, so the
        // caret lands right after the insert.
        let chars = Array(draft)
        let utf16 = min(max(composerCaret, 0), draft.utf16.count)
        let idx = String.Index(utf16Offset: utf16, in: draft)
        let charCaret = draft.distance(from: draft.startIndex, to: idx)
        let start = min(token.start, chars.count)
        let end = min(max(charCaret, start), chars.count)
        let head = String(chars[0..<start])
        let span = String(chars[start..<end])
        controller.insert(item.insert, replacingUTF16: NSRange(
            location: (head as NSString).length, length: (span as NSString).length))
        taToken = nil
        taItems = []
        composerFocused = true
    }

    // The staged attachments, Messages-style: INSIDE the input pill, above
    // the text, so the attachment and its caption visibly travel as one
    // message. Images show a real rounded thumbnail with the ✕ overlapping
    // its corner and the upload ring over the middle; files keep a pill.
    private var stagedChips: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(staged) { s in
                if let preview = s.preview {
                    imageChip(s, preview: preview)
                } else {
                    pillChip(s)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func imageChip(_ s: Staged, preview: PlatformImage) -> some View {
        ZStack {
            Image(platform: preview)
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            if s.attachment == nil {
                uploadRing(s.progress)
                    .frame(width: 26, height: 26)
            }
        }
        // Video thumbs wear a small play badge so they read as clips.
        .overlay(alignment: .bottomLeading) {
            if !s.isImage {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .padding(4)
            }
        }
        .overlay(alignment: .topTrailing) { unstageButton(s).offset(x: 7, y: -7) }
        .padding(.top, 7) // room for the overlapping ✕
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
    }

    private func pillChip(_ s: Staged) -> some View {
        HStack(spacing: 6) {
            if s.attachment == nil {
                uploadRing(s.progress).frame(width: 15, height: 15)
            } else {
                Text(fileIcon(s.name)).font(.system(size: 15))
            }
            Text(s.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
            unstageButton(s)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Capsule().fill(.primary.opacity(0.06)))
        .frame(maxWidth: 200)
    }

    private func uploadRing(_ progress: Double) -> some View {
        ZStack {
            Circle().stroke(.white.opacity(0.45), lineWidth: 3)
            Circle()
                .trim(from: 0, to: max(0.03, progress))
                .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.1), value: progress)
        }
        .shadow(color: .black.opacity(0.4), radius: 2)
    }

    private func unstageButton(_ s: Staged) -> some View {
        Button {
            onUnstage(s)
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 15))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .gray)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(s.name)")
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // The web composer's "+": stage photos and allowlisted documents.
            // The container passes nil in a default-command thread (To-do) —
            // text-only surface, matching the web and iOS composers.
            if let onPickFiles {
                Button(action: onPickFiles) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 28)) // same weight as the send button
                        // Messages.app: a real glyph on the disc — white in
                        // dark mode, dark grey in light — not the knocked-out
                        // transparent plus the monochrome fill gave.
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(scheme == .dark ? Color.white : Color(white: 0.3),
                                         .tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Attach files")
                .padding(.bottom, 4)
            }
            // ONE pill around attachments and text, the Messages read: what's
            // staged and what's typed are visibly the same message.
            VStack(alignment: .leading, spacing: 0) {
                if !staged.isEmpty {
                    stagedChips
                }
                // The NSTextView-backed field (MacComposerField): a real caret —
                // mid-text typeahead, Shift/⌥+Return newlines AT the caret (#819),
                // caret-preserving splices — and the base the rich stages of #890
                // build on. Plain text at this stage. Typeahead keys route through
                // the handlers: ↑↓ move, Tab/Return accept, Esc dismisses — Return
                // falls through to send when no menu is up; ↑ on an empty draft
                // edits the last message.
                MacComposerField(
                    text: $draft,
                    focused: $composerFocused,
                    height: $composerHeight,
                    caret: $composerCaret,
                    placeholder: placeholder,
                    fontSize: chatFontSize, // the feed's reading size, like the web composer
                    // Queued behind an upload = the message is committed; editing
                    // what's about to auto-send would race it.
                    isDisabled: sendQueued,
                    formatAsYouType: formatAsYouType,
                    controller: controller,
                    onSend: onSend,
                    onMoveUp: {
                        if !taItems.isEmpty {
                            taIndex = (taIndex + taItems.count - 1) % taItems.count
                            return true
                        }
                        if draft.isEmpty, editingID == nil { return onEditLatest() }
                        return false
                    },
                    onMoveDown: {
                        guard !taItems.isEmpty else { return false }
                        taIndex = (taIndex + 1) % taItems.count
                        return true
                    },
                    onAccept: {
                        guard !taItems.isEmpty, let token = taToken else { return false }
                        pick(taItems[taIndex], token: token)
                        return true
                    },
                    onEscape: {
                        if !taItems.isEmpty {
                            taToken = nil
                            taItems = []
                            return true
                        }
                        // Deeper Escape layers belong to the container (the
                        // main bar peels an open command panel here, before
                        // its reply/edit banners).
                        return onEscapeFallback()
                    },
                    onStagePaste: onStagePaste,
                    onStageDrop: onStageDrop
                )
                    // The field's height is pushed by the field itself (measured
                    // 1–9 lines) — SwiftUI never re-asks a representable when only
                    // its content changes.
                    .frame(height: composerHeight)
                    // Claim the row's full width (the + and send buttons keep
                    // their fixed sizes) — without this the HStack centres a
                    // short pill around the representable's measured width.
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    // Regaining the app drops the caret into the message box, the
                    // same courtesy the webview shell extends (focusComposer) —
                    // but ONLY from the pane actually on screen (every instance's
                    // pane stays mounted at opacity 0, and their writes were
                    // stealing focus from the visible composer), never over an
                    // open ⌘K palette (its own handler re-asserts its field), and
                    // from the CHANNEL's bar rather than an open thread's
                    // (focusOnActivate — you come back to the conversation, not
                    // to the reply you were parked in).
                    .onReceive(NotificationCenter.default.publisher(
                        for: NSApplication.didBecomeActiveNotification)) { _ in
                        guard focusOnActivate, !app.showPalette else { return }
                        DispatchQueue.main.async {
                            if !app.showPalette { composerFocused = true }
                        }
                    }
                    // Focus on open — asserted again a beat later AND when the
                    // feed reveals: a FocusState write in onAppear races the
                    // freshly-inserted (still invisible) field and loses.
                    .onAppear {
                        guard isActive else { return }
                        composerFocused = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            if isActive { composerFocused = true }
                        }
                    }
                    .onChange(of: settled) { _, isSettled in
                        if isSettled, isActive { composerFocused = true }
                    }
            }
            // The web composer: a bordered pill on the panel background,
            // not a filled grey field.
            .background(RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(.background))
            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 1))
            Button(action: onSend) {
                if sendQueued {
                    // Queued behind an in-flight upload — the web's .send-waiting.
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(hasContent ? AnyShapeStyle(Color.accentColor)
                                                    : AnyShapeStyle(.tertiary))
                }
            }
            .buttonStyle(.plain)
            .disabled(!hasContent)
            .accessibilityLabel("Send")
            .padding(.bottom, 4)
        }
        // Messages.app gives the input pill real breathing room below — the
        // old 6pt read as cramped against the window edge.
        .padding(EdgeInsets(top: 8, leading: 10, bottom: 12, trailing: 10))
    }

    // The container's send path keeps its own twin (fireQueuedSend) — both
    // read the same draft + staged, so they can't disagree.
    private var hasContent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !staged.isEmpty
    }

    private func composerBanner(_ title: String, detail: String?, cancelLabel: String,
                                onCancel: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold))
                if let detail, !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(ownsCancelKey ? .cancelAction : nil)
            .accessibilityLabel(cancelLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Opaque panel card: the banner floats over the feed since the inset
        // lost its .bar slab, and messages/typing showed straight through it.
        // A stroked edge, NOT a shadow — a shadow inside safeAreaInset made
        // the hosted scroll content vanish entirely on macOS.
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(theme.panel.resolved(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(.primary.opacity(0.10)))
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }
}
