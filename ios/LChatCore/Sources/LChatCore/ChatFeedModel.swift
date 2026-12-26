import Combine
import Foundation
import SwiftUI
import AVFoundation
import ImageIO

// One thread's decrypted message list, folded natively: history via
// GET /api/messages + live frames via ChatSocket, every blob opened on-device
// with the thread key (GroupKey — the same wire format chat.js encrypts;
// message-payload-vector.json is the drift gate). This is the native twin of
// the web feed's fold; rendering on top of it starts as the Mac debug pane
// (docs/native-chat.md commit 4) and grows into the native bubbles.
@MainActor
public final class ChatFeedModel: ObservableObject {
    // One rendered line — deliberately view-ready and minimal (plain text for
    // now; attachments/replies/reactions arrive one message type at a time).
    public struct Message: Identifiable, Equatable {
        // Server message id — the stable identity and sort key. For an OPTIMISTIC
        // copy (a message shown the instant you send it, before the server echoes
        // it back) this is a synthetic pending id that sorts after every real one;
        // its own echo upgrades this to the server id in place. `var`, not `let`,
        // for exactly that upgrade — see foldOptimistic.
        public var id: Int64
        public var name: String
        public var text: String
        public var mine: Bool
        public var at: Int64      // server created_at, seconds
        public var action: Bool = false // /me-style line, centred, no bubble
        public var edited: Bool
        public var attachments: [Attachment] = []
        public var reply: ReplyRef?    // set when this message quotes another
        public var reactions: [Reaction] = []
        // The reaction EVENTS folded so far, keyed by (emoji, uid) — the same
        // accumulate-then-derive fold as chat.js: the latest event per key wins
        // (on/off), `reactions` above is derived from it, and replaying history
        // is idempotent so a re-pull can never double-count.
        public var reactionEvents: [ReactionEvent] = []
        // Folded from the other direction: how many messages are in the reply
        // thread THIS message tops, and where that thread starts (the web's
        // "N Replies" tag). The tally counts THREAD replies only — replies
        // someone deliberately made in the thread (replyTo.thread); an
        // ordinary inline quote reply is already visible in the feed and adds
        // nothing here.
        public var replyCount: Int = 0
        public var firstReplyID: Int64?
        // For a THREAD reply: the id of the thread it's in — the id its
        // `replyTo` points straight at (the web's `replyRoot`). nil for
        // everything else, inline quote replies included: they're in no
        // thread. No container reads this today — they call the static
        // `threadRootID(of:)` — but it stays as the native twin of the web's
        // viewItems `replyRoot` (which IS read, for `data-reply-to`), and
        // it's what the vectors' expected_threads.roots is asserted against on
        // this side. Drop it only when the web drops `replyRoot`.
        public var threadRootID: Int64?
        // For a THREAD reply: its own view of that thread's tally — the SAME
        // number its root's `replyCount` shows (the web's viewItems
        // `threadCount`), so a quote card that doubles as a thread link can
        // never disagree with the root it points at. 0 for anything that isn't
        // a thread reply.
        public var threadReplyCount: Int = 0
        // "Convert to thread" (chat.js's `movedTo`): the thread a CONVERSION
        // moved this message into, after the fact. Derived, never authoritative
        // — the claim map on the model is the state, and applyConverts stamps
        // this from it on every publish, so a message that arrives after its
        // own conversion is stamped on arrival. nil for everything else.
        public var movedTo: Int64?
        // Whether an inline reply chain hangs under this message — the whole
        // gate on offering "Convert to thread", and exactly
        // `!inlineChainIDs(in:root:).isEmpty` (the vectors pin the two
        // together). Folded once per publish rather than asked per bubble,
        // because the containers build a MessageActions for every row on
        // screen and the walk itself is O(list).
        public var hasInlineChain: Bool = false
        // The decrypted payload as sent — an edit re-encrypts {…raw, text}, so
        // attachments/reply metadata survive the rewrite (chat.js does the same).
        public var raw = MessagePayload()
        // Optimistic-send state (web parity — chat.js pending/slow). `cid` is the
        // client id this copy was sent under; it's non-nil ONLY while unconfirmed,
        // and the matching key the echo upgrades on. `pending` = shown but not yet
        // acknowledged by the server. `slow` flips true if it's still unconfirmed
        // after 5s (the surface shows a subtle "Sending…"); `sentAt` (epoch ms) is
        // when the optimistic copy was folded. A confirmed/received message carries
        // cid == nil, pending == false.
        public var cid: String? = nil
        public var pending: Bool = false
        public var slow: Bool = false
        public var sentAt: Int64? = nil
        // 🤖 The pending id an upgraded optimistic copy was SHOWN under, kept
        // after its echo swaps `id` for the server id. nil for everything
        // that never went through the optimistic path.
        public var originID: Int64? = nil
        // 🤖 What a surface keys the ROW on — never `id`. The echo changes
        // `id`; a row keyed on it is destroyed and rebuilt (Mac: a fade +
        // a second pin pass; iOS: a structural reload + re-measure) a beat
        // after you send, which is how your own message landed on the web
        // before the native app that sent it. chat.js keys its rows on the
        // client id for life for the same reason (`"c"+cid`). Server-side
        // work (edit, react, reply, jump) still speaks `id`.
        public var viewID: Int64 { originID ?? id }
    }

    // One decrypted reaction event (type="reaction" payload) as folded into a
    // message — see Message.reactionEvents.
    public struct ReactionEvent: Equatable, Sendable {
        public var emoji: String
        public var uid: String
        public var on: Bool
        public var ts: Int64?
    }

    /// The fixed reaction set the UI offers (mirrors chat.js REACTIONS — the
    /// server can no longer enforce it, reactions are ciphertext to it now).
    public static let allowedReactions = ["👍", "❤️", "😂", "😮", "😢", "🎉"]

    /// The web's EDIT_WINDOW_MS: own messages are editable for 15 minutes
    /// (the server enforces it; this just decides whether to offer the action).
    public func canEdit(_ m: Message) -> Bool {
        m.mine && !m.action && Date().timeIntervalSince1970 - TimeInterval(m.at) < 15 * 60
    }

    /// The name to show above a bubble: the sender's CURRENT roster name
    /// (looked up by the uid inside the ciphertext), falling back to the name
    /// snapshot the sender stamped into the payload at send time. The lookup
    /// heals messages sent before a member picked a name — permanently
    /// nameless snapshots — and retitles history after a rename; the snapshot
    /// still covers uid-less legacy messages and members gone from the roster.
    /// Twin: the senderName resolution in chat.js (buildMessageEl).
    public func senderName(_ m: Message) -> String {
        if let uid = m.raw.uid, let label = senderNames[uid], !label.isEmpty { return label }
        return m.name
    }

    /// Whether two feed messages came from the same sender — the sender-run
    /// rule (consecutive same-sender bubbles share one name header). Prefer
    /// the uid (stable across renames, present even when the sender hadn't
    /// picked a name yet); the payload's name snapshot is only the tiebreak
    /// for uid-less legacy messages, and two nameless legacy messages never
    /// group — "" == "" says nothing about who sent them.
    /// Twin: sameSender in web/static/ui.js (chat.js viewItems).
    public static func sameSender(_ a: Message?, _ b: Message) -> Bool {
        guard let a else { return false }
        if let au = a.raw.uid, !au.isEmpty, let bu = b.raw.uid, !bu.isEmpty { return au == bu }
        return !a.name.isEmpty && a.name == b.name
    }

    // 🤖 A feed list viewed as (message, the one before it) rows, for a
    // ForEach that needs each row's neighbour (sender runs, day separators)
    // while staying keyed on message id. A lazy view over the one array: the
    // `Array(list.enumerated())` it replaces allocated and copied the whole
    // feed on every body pass, and re-read the list per row for `previous`.
    public struct Neighbours: RandomAccessCollection {
        public struct Row: Identifiable {
            public let message: Message
            public let previous: Message?
            public var id: Int64 { message.viewID }
        }
        private let list: [Message]
        public init(_ list: [Message]) { self.list = list }
        public var startIndex: Int { 0 }
        public var endIndex: Int { list.count }
        public subscript(i: Int) -> Row {
            Row(message: list[i], previous: i > 0 ? list[i - 1] : nil)
        }
    }

    /// EVERY loaded message, in server order — the fold's single source of
    /// truth: reply tallies, the thread views (threadItems), jump targets and
    /// unread/notification state all read this. The main feed does NOT: it
    /// renders `feedMessages` below.
    @Published public private(set) var messages: [Message] = [] {
        didSet {
            let oldFeed = feedMessages
            feedMessages = AdminChatLine.once(Self.mainFeedItems(messages))
            recordFeedChange(from: oldFeed) // ChatFeedModel+FeedChanges.swift
            // The Threads list is re-derived here rather than in a view body so
            // the menu's row and the open list read one answer. Assigned only
            // when it actually changed: a fold that leaves the list looking
            // identical must not invalidate the header (the web guards the same
            // repaint with threadListSignature).
            let rows = Self.threadListItems(messages)
            if rows != threadListRows { threadListRows = rows }
        }
    }
    /// This chat's threads, newest activity first — the Threads list's rows,
    /// and (empty or not) the gate on offering the list at all. Kept in step
    /// with `messages` by the didSet above; the rule itself is the pure
    /// `threadListItems(_:)`, vector-pinned.
    @Published public private(set) var threadListRows: [ThreadListRow] = []
    /// The MAIN FEED's list: `messages` minus the replies made in a thread
    /// (replyTo.thread — see ReplyRef), the Slack model: those live only in
    /// the thread view, and the feed shows their root's "N replies" tally
    /// instead. Kept in step with `messages` by its didSet so every fold path
    /// (history, live frames, edits, deletes, optimistic sends) publishes both
    /// without knowing; the feed containers subscribe to THIS one, so a
    /// thread reply arriving never scrolls, pins or regroups the transcript.
    /// The rule itself is the pure mainFeedItems(_:), vector-pinned.
    @Published public private(set) var feedMessages: [Message] = []
    // 🤖 The feed change log's state — see ChatFeedModel+FeedChanges.swift.
    var pendingFeedChange: FeedChange?
    public internal(set) var feedRevision = 0
    var feedChangeLog: [(revision: Int, change: FeedChange)] = []
    /// Bumped whenever a per-row input that lives OUTSIDE the messages changes
    /// (names, mutes, reveals, the mention index) — a container caching row
    /// keys rebuilds them all when it moves.
    public internal(set) var rowInputsRevision = 0
    /// "Convert to thread": every conversion this chat has folded, as claims
    /// (message id → the thread it moved into, plus the convert event's own id
    /// as the tie-break). This is the STATE — `movedTo` on each message is its
    /// projection, re-derived by refreshRollup on every publish, so a message
    /// arriving after its own conversion still lands in the thread.
    private var converts: [Int64: ThreadConvert] = [:]
    @Published public private(set) var status = "loading…"
    /// The roster's current decrypted names by uid, seeded and refreshed by
    /// NativeFeedModelCache from each ThreadStore fold — the bubble-header
    /// lookup (see senderName below).
    @Published public var senderNames: [String: String] = [:] { didSet { rowInputsRevision &+= 1 } }
    /// Who this member has muted (#578) — seeded and refreshed by
    /// NativeFeedModelCache from the ThreadStore's sealed prefs blob, the same
    /// route senderNames takes. Render-level only: the fold below is
    /// untouched, so unmuting reveals history intact.
    @Published public var mutedPeople: Set<String> = [] { didSet { rowInputsRevision &+= 1 } }
    /// The roster's @mention index (Mentions.swift) — seeded and refreshed by
    /// NativeFeedModelCache from each ThreadStore fold, the senderNames route.
    /// Render-level only: bubbles style "@PublishedName" runs against it.
    @Published public var mentionIndex: MentionIndex? { didSet { rowInputsRevision &+= 1 } }
    /// Muted stubs revealed this session, by message id. Deliberately not
    /// persisted: reopening the app re-folds — a mute means muted (the web's
    /// revealedMuted set, mirrored).
    @Published public private(set) var revealedMuted: Set<Int64> = [] { didSet { rowInputsRevision &+= 1 } }

    public func revealMuted(_ id: Int64) { revealedMuted.insert(id) }

    /// Whether a message renders as the quiet "Muted message" stub: a muted
    /// member's, not mine, not yet revealed. uid-less legacy messages never
    /// fold — there's nothing to key the mute on (web renderItem's exact rule).
    public func foldsAsMuted(_ m: Message) -> Bool {
        guard !m.mine, let uid = m.raw.uid, !uid.isEmpty else { return false }
        return mutedPeople.contains(uid) && !revealedMuted.contains(m.id)
    }
    /// Names currently typing (insertion order), for typingSummary above the
    /// composer. Fed by ephemeral chat.typing beats; entries expire on their
    /// own clock.
    @Published public private(set) var typing: [String] = []
    private var typingExpiry: [String: Date] = [:]
    private var typingSweep: Timer?
    // Outgoing beat throttle (chat.js: a beat every 10s while typing, each
    // carrying a 15s expiry; an explicit 0 clears on empty/send/idle).
    private var lastBeatSent = Date.distantPast
    private var beating = false
    private var idleTimer: Timer?
    /// True once scroll-back has reached the beginning of the thread.
    @Published public private(set) var exhausted = false
    /// An ended DM (issue #578): the server refuses new messages for both
    /// parties, so the feed's composer gives way to the closed banner. Seeded
    /// from the thread row, kept live by the dm_closed/dm_reopened frames.
    @Published public private(set) var dmClosed = false
    /// True once the first history page is in — the scroll-back trigger must
    /// not fire during initial render.
    @Published public private(set) var ready = false
    private var loadingOlder = false
    private var lastOlderLoad = Date.distantPast
    // The connect-time re-pull's debounce inputs: only a RE-connect can have
    // missed frames, and a pull in flight (or one that just landed) already
    // covers the socket's first connect — see onStatus in start().
    private var hasConnected = false
    private var loadingHistory = false
    private var lastHistoryLoad = Date.distantPast
    // 🤖 The history trim's state (FeedTrim; trimHistoryIfIdle below). Holds
    // are opaque keys from whoever needs the loaded rows to stay put — not
    // @Published: nothing renders from them. pageBackDepth counts jump walks
    // in flight (a counter, so two overlapping walks can't release each
    // other). storeFloor is the oldest id a trim dropped: rows in
    // [storeFloor, oldest loaded) were folded here and mirrored to the store,
    // so scroll-back re-reads them from disk instead of the network; nil =
    // never trimmed, every path behaves exactly as before.
    private var trimHolds: Set<String> = []
    private var pageBackDepth = 0
    private var storeFloor: Int64?

    private let instance: SavedInstance
    /// The sender's screen name — stamped into every outgoing payload, and the
    /// composer's /me line.
    ///
    /// `instance.screenName` is THIS DEVICE's copy, and it is routinely empty:
    /// a space claimed from anything but an add-device link starts nameless
    /// (SpaceCreate.claim) and the setup conversation names us later — on
    /// whichever device answered, so a second device keeps its blank forever.
    /// Everything it stamped then read as "Someone" wherever a payload's own
    /// `name` is the only source (sidebar previews, push copy). So fall back to
    /// my roster label: the name every other member already sees. Web twin:
    /// stampName() in shell.js.
    public var myScreenName: String {
        instance.screenName.isEmpty ? (senderNames[myUserId] ?? "") : instance.screenName
    }
    private let threadID: String
    private let threadKind: String
    private let threadKeyB64: String
    private let myUserId: String
    private let api: LChatAPI?
    private let key: GroupKey?
    private var socket: ChatSocket?

    // Tamper evidence (docs/tamper-evidence.md, #573): the per-instance monitor,
    // set by the app after creating the model. Outgoing messages carry its
    // verified head as `_ckpt`; incoming `_ckpt` is compared to detect a server
    // that showed members different histories. nil = feature inert.
    public var integrity: IntegrityMonitor?

    /// Compare a decrypted payload's gossip (if any) against our verified chain
    /// head. Called on EVERY inbound decrypt path — live, history, reactions —
    /// because the server chooses which path a message arrives by. `own`
    /// messages still compare (per-device split view) but don't count as peers.
    private func noteGossip(_ payload: MessagePayload?, own: Bool) {
        if let g = payload?._ckpt { integrity?.gossipIn(g, countPeer: !own) }
    }

    // ---- group apps (the web's groupapps registry, folded natively) ---------

    /// The mini-apps added to this GROUP chat (⋮ → Add apps on the web),
    /// already filtered to the catalog like the web's groupAppsFor — always
    /// empty for DMs/self threads. Drives the header's Chat|App switch.
    @Published public private(set) var groupApps: [GroupApps.Item] = []
    // The fold inputs: the encrypted slot-"apps" snapshot's seed + horizon,
    // plus every groupapps.* event seen (keyed by server message id so pages
    // can arrive in any order and the recompute stays deterministic).
    private var groupAppsSeed: [GroupApps.Item] = []
    private var groupAppsUpTo: Int64 = 0
    private var groupAppsEvents: [Int64: GroupApps.Event] = [:]

    // The off-main crypto lane: every per-frame decrypt and every outgoing
    // encrypt runs detached through this serial chain — the main actor never
    // touches AES — while arrival/send ORDER is preserved (a message and its
    // edit must fold in sequence; two sends must reach the socket in the order
    // they were typed). One frame's work is tiny; the chain exists for order,
    // not throughput.
    private var offMainChain: Task<Void, Never>?

    private func enqueueOffMain(_ job: @escaping @Sendable () async -> Void) {
        offMainChain = Task.detached(priority: .userInitiated) { [prev = offMainChain] in
            await prev?.value
            await job()
        }
    }

    // decrypt (detached) → fold (main): the shape every inbound frame uses.
    private func decryptThenFold<T: Sendable>(_ decrypt: @escaping @Sendable () -> T?,
                                              fold: @escaping @MainActor (ChatFeedModel, T) -> Void) {
        enqueueOffMain { [weak self] in
            guard let value = decrypt(), let self else { return }
            await MainActor.run { fold(self, value) }
        }
    }

    public init(instance: SavedInstance, thread: ChatThread, myUserId: String) {
        self.instance = instance
        self.threadID = thread.id
        self.threadKind = thread.kind
        self.threadKeyB64 = thread.threadKeyB64
        self.myUserId = myUserId
        self.api = instance.baseURL.map { LChatAPI(baseURL: $0, token: instance.deviceToken) }
        self.key = Data(base64urlEncoded: thread.threadKeyB64).flatMap { try? GroupKey(rawKey: $0) }
        self.dmClosed = thread.dmClosed
    }

    /// Adopt a fresher closed-flag than the live frames delivered — the cache
    /// syncs a parked model from the row it's re-handed (the other side may
    /// have acted while the app was suspended), and ThreadStore's own
    /// close/reopen applies here without waiting for the echo frame.
    public func noteDMClosed(_ closed: Bool) {
        if dmClosed != closed { dmClosed = closed }
    }

    #if DEBUG
    /// Feed-container tests drive the published stream directly — the setters
    /// are private so nothing in the app can bypass the fold, but geometry
    /// tests need a model with known content and no server.
    public func _testInject(messages: [Message]? = nil, typing: [String]? = nil) {
        if let messages { self.messages = messages; ready = true }
        if let typing { self.typing = typing }
    }

    // 🤖 The live-frame path without a socket, for FoldCostGateTests: feed a
    // frame exactly as ChatSocket.onFrame would, then wait for its off-main
    // decrypt and main-actor fold to land. The settle loops because a fold
    // can enqueue more work behind itself; once the chain's tail stops
    // changing, every frame handed in so far has folded.
    public func _testApply(_ frame: ChatSocket.Frame) { apply(frame) }

    // 🤖 The live fold for one already-built message — foldDecrypted minus
    // the decrypt: the same incremental fold, rollup and change-log entry, run
    // synchronously so a container's perf scenario can time an arrival the
    // way the app sees one (`_testInject` replaces the list: always a reset).
    public func _testFoldLive(_ m: Message) {
        var list = messages
        let outcome = Self.foldOptimistic(m, pairCid: nil, pending: false, into: &list)
        let full = refreshRollup(&list, after: outcome.rollupChange)
        pendingFeedChange = Self.feedChange(for: outcome, fullRollup: full, in: list)
        messages = list
    }

    public func _testSettle() async {
        while let tail = offMainChain {
            await tail.value
            if offMainChain == tail { return }
        }
    }
    #endif

    /// Where an attachment's encrypted bytes live + the key to open them — an
    /// AvatarSource because it's the same fetch+decrypt (BlobImageLoader), just
    /// with the thread key instead of the instance key.
    public func blobSource(_ att: Attachment) -> AvatarSource? {
        guard let base = instance.baseURL else { return nil }
        return AvatarSource(blobID: att.id, keyB64: threadKeyB64,
                            baseURL: base, token: instance.deviceToken)
    }

    /// An attachment's decrypted bytes — the download path (file chips, video).
    /// Cached in memory by blob id (RAM only, like the web's object-URL cache —
    /// nothing decrypted ever lands on disk), so replaying a clip is instant.
    /// `onProgress` (0…1, main thread) drives the radial ring on the video
    /// card, mirroring the web's streamed loadBlob.
    public func blobData(_ att: Attachment,
                         onProgress: (@MainActor (Double) -> Void)? = nil) async -> Data? {
        if let hit = BlobDataCache.shared.get(att.id) { return hit }
        guard let source = blobSource(att),
              var comps = URLComponents(
                url: source.baseURL.appending(path: "api/blob").appending(path: source.blobID),
                resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: source.token)]
        guard let url = comps.url, let key else { return nil }
        let data: Data?
        if let onProgress {
            data = await fetchWithProgress(url: url, onProgress: onProgress)
        } else {
            data = await plainFetch(url: url)
        }
        // A video/file blob is tens of MB — its AES-GCM open must never run on
        // the main actor (this class's home).
        guard let plain = await Task.detached(priority: .userInitiated, operation: {
            data.flatMap { try? key.decryptBytes($0) }
        }).value else { return nil }
        BlobDataCache.shared.put(att.id, plain)
        return plain
    }

    // Unfurl results: successes cache for the model's lifetime; failures only
    // briefly. Caching nil forever meant a recipient who raced the poster's
    // first fetch (or crossed a network blip) never got the card until they
    // reopened the thread — the web evicts failures for the same reason
    // (chat.js addLinkPreview); the TTL is what stops re-render retry storms.
    private var unfurlCache: [URL: LinkPreview] = [:]
    private var unfurlEmptyAt: [URL: Date] = [:]
    // The live fetch per URL, shared by every caller — NOT a bare in-flight
    // flag. A second caller used to get nil back and cache that as "nothing to
    // show", which is exactly what happens to your OWN message: its row is
    // rebuilt the instant the echo swaps the pending id for the real one, and
    // the replacement row asks again mid-fetch.
    private var unfurlInFlight: [URL: Task<LinkPreview?, Never>] = [:]
    private static let unfurlRetryAfter: TimeInterval = 60

    /// Synchronous peek at the unfurl cache — height pre-measurement needs to
    /// know NOW whether a card will render (.some(nil) = known-empty).
    public func cachedUnfurl(_ url: URL) -> LinkPreview?? {
        if let hit = unfurlCache[url] { return hit }
        if let at = unfurlEmptyAt[url], Date().timeIntervalSince(at) < Self.unfurlRetryAfter {
            return .some(nil)
        }
        return .none
    }

    #if DEBUG
    /// Stands in for the server fetch, so unfurl's sharing and cancellation
    /// rules are testable without a network.
    public var _testUnfurlFetch: ((URL) async -> LinkPreview?)?
    #endif

    private var unfurlFetch: ((URL) async -> LinkPreview?)? {
        #if DEBUG
        if let _testUnfurlFetch { return _testUnfurlFetch }
        #endif
        guard let api else { return nil }
        return { await api.unfurl($0) }
    }

    /// The link-preview card for a URL (cached; nil = nothing to show).
    public func unfurl(_ url: URL) async -> LinkPreview? {
        if let known = cachedUnfurl(url) { return known }
        guard let fetch = unfurlFetch else { return nil }
        // The fetch must OUTLIVE its caller. A row's `.task` is cancelled when
        // the row goes away, and the poster's own row goes away a beat after
        // the send — a child fetch died with it, came back as a failure, and
        // negative-cached the card away for a minute, so the card only ever
        // appeared after a reload. An unstructured Task doesn't inherit that
        // cancellation, so the replacement row simply awaits the same fetch.
        if let live = unfurlInFlight[url] { return await live.value }
        let task = Task { [weak self] () -> LinkPreview? in
            let preview = await fetch(url)
            guard let self else { return preview }
            if let preview {
                self.unfurlCache[url] = preview
                self.unfurlEmptyAt[url] = nil
            } else {
                self.unfurlEmptyAt[url] = Date()
            }
            self.unfurlInFlight[url] = nil
            return preview
        }
        unfurlInFlight[url] = task
        return await task.value
    }

    // ---- uploads (the native chatAppUpload) -------------------------------

    /// Stage an image: downscale + re-encode (EXIF gone), encrypt, upload.
    /// Returns the attachment metadata that rides INSIDE the encrypted payload
    /// — the server only ever sees ciphertext tagged with the thread for GC.
    public func uploadImage(_ data: Data, name: String,
                            onProgress: (@MainActor (Double) -> Void)? = nil) async -> Attachment? {
        // Decode + downscale + re-encode is the heaviest client-side work a
        // send can do — off the main actor with the crypto.
        guard let processed = await Task.detached(priority: .userInitiated,
                                                  operation: { processImage(data) }).value,
              processed.bytes.count <= maxUploadBytes,
              let id = await upload(processed.bytes, onProgress: onProgress) else { return nil }
        // The BlurHash placeholder, hashed from a ~32px re-decode of the upload
        // bytes (DCT cost is O(pixels) — never hash the full image).
        let bh = await Task.detached(priority: .utility, operation: { () -> String? in
            guard let src = CGImageSourceCreateWithData(processed.bytes as CFData, nil),
                  let tiny = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 32,
                  ] as CFDictionary) else { return nil }
            return Blurhash.encode(tiny)
        }).value
        let base = name.replacingOccurrences(of: "\\.[^.]+$", with: "", options: .regularExpression)
        return Attachment(id: id, name: base + ".jpg", type: "image/jpeg",
                          w: processed.w, h: processed.h, size: Int64(processed.bytes.count),
                          bh: bh)
    }

    /// Stage a video, the web's send-and-play shape: the clip uploads whole
    /// (≤50MB) plus a client-extracted poster frame — the server can't make
    /// one, it only holds ciphertext. Dims (rotation applied), duration and
    /// the poster's blob id ride inside the encrypted payload; a failed poster
    /// is tolerated, exactly like the web.
    public func uploadVideo(_ data: Data, name: String, mimeType: String?,
                            onProgress: (@MainActor (Double) -> Void)? = nil) async -> Attachment? {
        guard data.count <= maxVideoUploadBytes,
              let id = await upload(data, onProgress: onProgress) else { return nil }
        var att = Attachment(id: id, name: name, type: mimeType ?? "video/mp4",
                             size: Int64(data.count))
        // Metadata + poster via the same in-memory loader the player uses —
        // the plaintext clip never touches disk here either.
        let loader = MemoryVideoAsset(data: data, mimeType: mimeType)
        let asset = loader.makeAsset()
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let rotated = size.applying(transform)
                att.w = Int(abs(rotated.width).rounded())
                att.h = Int(abs(rotated.height).rounded())
            }
        }
        if let dur = try? await asset.load(.duration), dur.seconds.isFinite {
            att.dur = dur.seconds.rounded()
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxImageDim, height: maxImageDim)
        if let poster = try? await generator.image(at: .zero).image,
           let bytes = jpegData(from: poster) {
            att.poster = await upload(bytes) // optional — nil just means no poster
        }
        return att
    }

    /// Stage an allowlisted document (fileAllowed) verbatim: encrypt + upload.
    public func uploadFile(_ data: Data, name: String, mimeType: String?,
                           onProgress: (@MainActor (Double) -> Void)? = nil) async -> Attachment? {
        guard fileAllowed(name), data.count <= maxUploadBytes,
              let id = await upload(data, onProgress: onProgress) else { return nil }
        return Attachment(id: id, name: name, type: mimeType ?? "application/octet-stream",
                          size: Int64(data.count))
    }

    // Encrypt + POST /api/upload?token&thread (raw bytes body) → the blob id.
    // onProgress (0…1, main thread) reports request-body bytes sent — the
    // upload twin of fetchWithProgress, via a per-task delegate.
    private func upload(_ plain: Data,
                        onProgress: (@MainActor (Double) -> Void)? = nil) async -> String? {
        guard let key, let base = instance.baseURL,
              var comps = URLComponents(url: base.appending(path: "api/upload"),
                                        resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "token", value: instance.deviceToken),
            URLQueryItem(name: "thread", value: threadID),
        ]
        // Encrypting a full-size attachment (up to 50 MB video) off main.
        guard let url = comps.url,
              let enc = await Task.detached(priority: .userInitiated,
                                            operation: { try? key.encryptBytes(plain) }).value
        else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        struct Resp: Decodable { let id: String? }
        let delegate = onProgress.map(UploadProgress.init)
        guard let (data, resp) = try? await URLSession.shared.upload(for: req, from: enc,
                                                                     delegate: delegate),
              let http = resp as? HTTPURLResponse, http.statusCode < 300,
              let r = try? JSONDecoder().decode(Resp.self, from: data) else { return nil }
        return r.id
    }

    private final class UploadProgress: NSObject, URLSessionTaskDelegate {
        private let onProgress: @MainActor (Double) -> Void
        init(onProgress: @escaping @MainActor (Double) -> Void) { self.onProgress = onProgress }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            guard totalBytesExpectedToSend > 0 else { return }
            let p = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
            Task { @MainActor in self.onProgress(p) }
        }
    }

    private func plainFetch(url: URL) async -> Data? {
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return data
    }

    // A delegate-based fetch, because the one-shot async API can't observe
    // download progress. The session retains its delegate until invalidated.
    private func fetchWithProgress(url: URL,
                                   onProgress: @escaping @MainActor (Double) -> Void) async -> Data? {
        await withCheckedContinuation { cont in
            let delegate = ProgressFetch(onProgress: onProgress) { cont.resume(returning: $0) }
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            session.dataTask(with: url).resume()
            session.finishTasksAndInvalidate()
        }
    }

    private final class ProgressFetch: NSObject, URLSessionDataDelegate {
        private let onProgress: @MainActor (Double) -> Void
        private let done: (Data?) -> Void
        // A URLSession serialises its delegate callbacks on its delegateQueue
        // (nil → a private serial queue), so these are only ever touched one at
        // a time — despite the delegate protocol requiring Sendable. The
        // compiler can't prove that serialisation, hence nonisolated(unsafe).
        private nonisolated(unsafe) var buffer = Data()
        private nonisolated(unsafe) var expected: Int64 = 0
        private nonisolated(unsafe) var ok = false

        init(onProgress: @escaping @MainActor (Double) -> Void, done: @escaping (Data?) -> Void) {
            self.onProgress = onProgress
            self.done = done
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            ok = (response as? HTTPURLResponse)?.statusCode == 200
            expected = response.expectedContentLength
            if expected > 0 { buffer.reserveCapacity(Int(expected)) }
            completionHandler(ok ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            buffer.append(data)
            guard expected > 0 else { return }
            let p = min(1, Double(buffer.count) / Double(expected))
            Task { @MainActor in self.onProgress(p) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            done(error == nil && ok ? buffer : nil)
        }
    }

    public func start() {
        // Idempotent: a parked model (NativeFeedModelCache) is re-attached on
        // every visit — its socket and messages are already live.
        guard socket == nil else { return }
        guard let api, key != nil, let base = instance.baseURL else {
            status = "no usable key for this chat"
            return
        }
        Task { await loadHistory(api) }
        if threadKind == "group" { Task { await seedGroupApps(api) } }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { [weak self] frame in self?.apply(frame) }
        socket?.onStatus = { [weak self] s in
            guard let self else { return }
            self.status = s
            guard s == "connected" else { return }
            // A reconnect may have missed frames; re-pull history (upsert by id,
            // so this is idempotent) to converge. The socket's FIRST connect is
            // exempt while the open's own pull is in flight or just landed —
            // re-pulling then re-ran the whole fetch→fold→publish moments after
            // the initial page, doubling the open's layout work for no new data.
            let reconnect = self.hasConnected
            self.hasConnected = true
            if !reconnect,
               self.loadingHistory || Date().timeIntervalSince(self.lastHistoryLoad) < 3 {
                return
            }
            if !self.messages.isEmpty { Task { await self.loadHistory(api) } }
        }
        self.socket = socket
        socket?.start()
    }

    // Nils the socket so a later start() can revive the model — an evicted
    // parked model that a live view still holds must be restartable, never
    // permanently dead.
    public func stop() {
        socket?.stop()
        socket = nil
    }

    // The socket's URLSession retains its delegate (the socket) — stop() is
    // what breaks that, so a model released without it would leak its socket.
    deinit { socket?.stop() }

    // The outgoing envelope — EXACTLY what shell.js emit builds: the app event
    // ({text}, later +replyTo/attachments) stamped with name, ts (ms) and uid.
    // Untyped, like every message the web sends today (message.js's type stamp
    // is still future work there too). native-message-vector.json pins this
    // shape from the other direction: the web must decrypt what we encrypt.
    private struct Outgoing: Encodable {
        let text: String
        let name: String
        let ts: Int64
        var uid: String?
        var action: Bool?          // /me-style centred line, not a bubble
        var attachments: [Attachment]?
        var replyTo: ReplyRef?
        var _ckpt: CkptGossip?     // tamper-evidence gossip (nil = omitted)
        var _cid: String?          // optimistic-send client id (rides back in our own echo)
    }

    // A typed mini-app event (todo.add, remind.add, …) — the web's ctx.emit
    // envelope: the event fields plus the transport-stamped name/ts/uid. The id
    // is the app entity's stable identity; `when`/`sid` are remind.add's extras
    // (nil optionals are omitted, so a todo.add carries neither — the event
    // vectors pin both shapes).
    private struct AppEventOut: Encodable {
        let type: String
        let id: String
        let text: String
        let name: String
        let ts: Int64
        var uid: String?
        var when: Double?  // remind.add: fire time, epoch ms
        var sid: String?   // remind.add: server schedule id ("" = offline fallback)
        var _cid: String?  // optimistic-send client id (rides back in our own echo)
    }

    // Encrypt an outgoing payload and send it, on the off-main lane (the lane
    // also guarantees two sends leave in the order they were typed). Callers
    // check socket.isLive FIRST so "keep the typed text on a down socket"
    // still gets its synchronous answer; a socket that dies in the gap just
    // drops the frame, exactly as today's fire-and-forget send did.
    private func encryptAndSend<T: Encodable & Sendable>(_ payload: T, via socket: ChatSocket) {
        guard let key else { return }
        let tid = threadID
        enqueueOffMain {
            guard let blob = try? key.encryptJSON(payload),
                  let frame = try? JSONEncoder().encode(OutFrame(thread_id: tid, blob: blob)),
                  let json = String(data: frame, encoding: .utf8) else { return }
            socket.send(json)
        }
    }

    /// Emit a mini-app event into this thread (the default-command path: plain
    /// text typed into To-do becomes todo.add). Encrypted + sent like any
    /// message; the echo folds back through the app projection, so the action
    /// line appears exactly as it would from the web. `id` defaults to a fresh
    /// entity id; remind.add passes its own so the scheduled fire matches.
    @discardableResult
    public func sendAppEvent(type: String, text: String, id: String = UUID().uuidString,
                             when: Double? = nil, sid: String? = nil) -> Bool {
        guard !text.isEmpty, key != nil, let socket, socket.isLive else { return false }
        var payload = AppEventOut(type: type, id: id, text: text,
                                  name: myScreenName,
                                  ts: Int64(Date().timeIntervalSince1970 * 1000))
        if !myUserId.isEmpty { payload.uid = myUserId }
        payload.when = when
        payload.sid = sid
        // The same transport-level client id chat carries. App events project
        // asynchronously through the app host, so there's no optimistic projection
        // to render yet — but the wire field is uniform, so that can build on this
        // seam later without a protocol change.
        payload._cid = UUID().uuidString
        encryptAndSend(payload, via: socket)
        typingBeat(active: false)
        return true
    }

    // The scheduled remind.fire payload — encrypted NOW and held by the server
    // until the due moment (remind.js addReminder's shape: the reminder text
    // rides ONLY inside the encrypted notice).
    private struct RemindFireOut: Encodable {
        let type = "remind.fire"
        let id: String
        let notice: Notice
        let name: String
        let ts: Int64
        var uid: String?
        struct Notice: Encodable {
            let title: String
            let body: String
        }
    }

    /// The full native reminder write path, mirroring remind.js addReminder:
    /// schedule the future remind.fire FIRST (its encrypted notice is what
    /// alerts every device), then record the reminder via remind.add carrying
    /// the schedule id — or "" when scheduling failed (offline), which the
    /// render ticker fires best-effort, exactly like the web. If the emit then
    /// fails (socket down), the fresh schedule is CANCELLED before returning —
    /// otherwise no remind.add would ever record its sid, and the user's retry
    /// would stack a second, uncancellable alarm on top of the orphan.
    public func addReminder(text: String, when: Double) async -> Bool {
        guard let key else { return false }
        let id = UUID().uuidString
        var sid: String? = nil
        var fire = RemindFireOut(id: id, notice: .init(title: "⏰ Reminder", body: text),
                                 name: myScreenName,
                                 ts: Int64(Date().timeIntervalSince1970 * 1000))
        if !myUserId.isEmpty { fire.uid = myUserId }
        // The seconds conversion must never trap: Int64(Double) crashes on
        // out-of-range/infinite input, and the parser accepts arbitrarily big
        // relative times exactly like the web — whose server just answers 400
        // ("deliver_at out of range", the scheduleHorizon check) and the add
        // falls back to sid "". So the guard here is ONLY trap-safety; the
        // server stays the one range authority for both platforms.
        let sec = when / 1000
        if let api, sec.isFinite, sec > 0, sec < 9e18 { // Int64-conversion safety, not policy
            let sendable = fire
            let blob = await Task.detached(priority: .userInitiated,
                                           operation: { try? key.encryptJSON(sendable) }).value
            if let blob {
                sid = await api.schedule(thread: threadID, deliverAt: Int64(sec), blob: blob)
            }
        }
        let sent = sendAppEvent(type: "remind.add", text: text, id: id, when: when, sid: sid ?? "")
        if !sent, let sid, let api {
            await api.unschedule(sid) // never orphan a fire no remind.add points at
        }
        return sent
    }

    // ---- group apps: seed + fold + emit -------------------------------------

    /// Seed the group-apps fold from the thread's encrypted slot-"apps"
    /// snapshot (what the web saves on every fold advance). History windows at
    /// 100 messages, so without this an app added long ago would be invisible;
    /// with it, only events NEWER than the snapshot's horizon matter — exactly
    /// the window loadHistory already fetches.
    private func seedGroupApps(_ api: LChatAPI) async {
        guard let key else { return }
        guard let state = await api.threadState(thread: threadID, slot: "apps"),
              !state.blob.isEmpty else { return }
        let blob = state.blob
        let parsed = await Task.detached(priority: .userInitiated) {
            (try? key.decryptData(blob: blob)).flatMap(GroupApps.parseSnapshot)
        }.value
        guard let parsed else { return }
        groupAppsSeed = parsed.seed
        groupAppsUpTo = parsed.upTo
        recomputeGroupApps()
    }

    // The groupapps.* wire shape — the event fields plus the transport
    // envelope's name/ts (ts is ms; tolerate a float, JS numbers are doubles).
    private struct GroupAppsWire: Decodable {
        let type: String?
        let app: String?
        let name: String?
        let ts: Double?
    }

    nonisolated static func groupAppsEvent(_ blob: String, key: GroupKey) -> GroupApps.Event? {
        guard let w = try? key.decryptJSON(GroupAppsWire.self, blob: blob),
              let type = w.type, type.hasPrefix("groupapps."),
              let app = w.app, !app.isEmpty else { return nil }
        return GroupApps.Event(type: type, app: app, by: w.name ?? "",
                               ts: Int64(w.ts ?? 0))
    }

    private func foldGroupAppsEvent(id: Int64, _ e: GroupApps.Event) {
        guard threadKind == "group", groupAppsEvents[id] != e else { return }
        groupAppsEvents[id] = e
        recomputeGroupApps()
    }

    /// This space's app registry — the group-apps read filter and the Apps
    /// sheet both draw from it (docs/native-apps.md phase 2).
    public var registry: AppRegistry { AppRegistry.shared(origin: instance.origin) }
    private var registryWatch: AnyCancellable?

    /// The read-time install filter depends on the catalogue, which can learn
    /// an app AFTER the fold ran (a member app deployed mid-session): refold
    /// when it changes, or a fresh install stays invisible until the next
    /// event happens to arrive.
    private func watchRegistry() {
        guard registryWatch == nil else { return }
        registryWatch = registry.$manifests
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recomputeGroupApps() }
    }

    private func recomputeGroupApps() {
        watchRegistry()
        // Read-time filter against the registry (the web's groupAppsFor):
        // installs of apps this client knows AND that are chat-capable
        // surface; anything else folds but stays inert.
        let folded = registry.known(GroupApps.fold(seed: groupAppsSeed,
                                                   upTo: groupAppsUpTo,
                                                   events: groupAppsEvents))
        if folded != groupApps { groupApps = folded }
    }

    /// Add or remove a mini-app on this group — an ordinary encrypted event in
    /// the group's log (the web's ⋮ → Add apps emit), folded by every member.
    @discardableResult
    public func sendGroupAppEvent(add: Bool, app: String) -> Bool {
        guard threadKind == "group", !app.isEmpty, key != nil,
              let socket, socket.isLive else { return false }
        var payload = GroupAppsOut(type: add ? "groupapps.add" : "groupapps.remove",
                                   app: app, name: myScreenName,
                                   ts: Int64(Date().timeIntervalSince1970 * 1000))
        if !myUserId.isEmpty { payload.uid = myUserId }
        encryptAndSend(payload, via: socket)
        // Apps that gate their content behind an "open" event (board) fire it
        // right after the add, exactly like the web's installGroupApp —
        // without it the app renders silently empty for every member.
        if add, let ev = registry.manifest(app)?.openEvent, !ev.isEmpty {
            var open = OpenEventOut(type: ev, name: myScreenName,
                                    ts: Int64(Date().timeIntervalSince1970 * 1000))
            if !myUserId.isEmpty { open.uid = myUserId }
            encryptAndSend(open, via: socket)
        }
        return true
    }

    // The bare emit envelope for an app's openEvent — {type} stamped with
    // name/ts/uid like every app event.
    private struct OpenEventOut: Encodable {
        let type: String
        let name: String
        let ts: Int64
        var uid: String?
    }

    // The outgoing groupapps event — shell.js's emit envelope around
    // {type, app}: stamped with name, ts (ms) and uid like every app event.
    private struct GroupAppsOut: Encodable {
        let type: String
        let app: String
        let name: String
        let ts: Int64
        var uid: String?
    }

    /// Broadcast a /me-style action line ("Paul waves") — the composer builds
    /// the full text; here it rides with action:true, like the web's ctx.emit.
    @discardableResult
    public func sendAction(_ text: String) -> Bool {
        guard !text.isEmpty, key != nil, let socket, socket.isLive else { return false }
        var payload = Outgoing(text: text, name: myScreenName,
                               ts: Int64(Date().timeIntervalSince1970 * 1000))
        if !myUserId.isEmpty { payload.uid = myUserId }
        payload.action = true
        encryptAndSend(payload, via: socket)
        typingBeat(active: false)
        return true
    }

    // One hub action frame (react/unreact/delete/edit) — nil fields are
    // omitted, matching the web's hand-built JSON.
    private struct ActionFrame: Encodable {
        let type: String
        let thread_id: String
        var message_id: Int64?
        var emoji: String?
        var blob: String?
    }

    @discardableResult
    private func sendFrame<T: Encodable>(_ frame: T) -> Bool {
        guard let socket,
              let data = try? JSONEncoder().encode(frame),
              let json = String(data: data, encoding: .utf8) else { return false }
        return socket.send(json)
    }

    /// Toggle a reaction, like the web's toggleReaction: react if it isn't
    /// yours yet, unreact if it is. A reaction is an end-to-end encrypted event
    /// (type="reaction") sent as an ordinary message — the server never sees
    /// the emoji or the target; every client folds the event into the target's
    /// tally. targetUid (the reacted-to message's author) rides inside the
    /// ciphertext so push handlers can show the notification only to the author;
    /// targetText (its snippet) rides along so the sidebar can quote what was
    /// reacted to without loading the thread.
    public func toggleReaction(_ id: Int64, emoji: String) {
        guard Self.allowedReactions.contains(EmojiSkinTone.reactionBase(emoji)), key != nil,
              let socket, socket.isLive,
              let m = messages.first(where: { $0.id == id }) else { return }
        let mine = m.reactions.first { $0.emoji == emoji }?.isMine ?? false
        // The quote goes through the markdown plain projection, like every
        // other preview line — raw text would show the marks the bubble renders
        // as styling. Projected at the stamp, so no payload carries them.
        var quoted = m.raw
        quoted.text = markdownPlainText(m.raw.text ?? "")
        var payload = MessagePayload(type: "reaction",
                                     name: myScreenName,
                                     ts: Int64(Date().timeIntervalSince1970 * 1000),
                                     targetSid: id,
                                     targetUid: m.raw.uid,
                                     emoji: emoji,
                                     on: !mine,
                                     targetText: replySnippet(quoted))
        if !myUserId.isEmpty { payload.uid = myUserId }
        encryptAndSend(payload, via: socket)
        // Optimistic local fold so the chip responds instantly; the echo frame
        // replays the same event and the (emoji, uid)-keyed fold is idempotent.
        applyReactionEvent(payload)
    }

    /// "Convert to thread": move the inline reply chain hanging under `root`
    /// out of the transcript and into a thread rooted on it. Like a reaction
    /// this is an end-to-end encrypted event sent as an ordinary message — the
    /// server never sees the root, the ids, or that a thread exists at all;
    /// every client folds the event and derives the same feed.
    ///
    /// `ids` is derived by the CALLER from inlineChainIDs, so what moved is
    /// fixed at the moment of the tap rather than re-derived differently on
    /// each device. No optimistic fold (the reaction path's local echo exists
    /// because a tap must feel instant; a conversion is a confirmed, one-way
    /// act and can wait for its own echo, which keeps the claim map keyed
    /// purely on real server ids).
    ///
    /// Returns false on a down socket, and the caller MUST say so: nothing
    /// about a failed conversion is visible — the chain simply stays where it
    /// was, which is exactly what it looks like when nobody converted anything
    /// — so after confirming a one-way act the reader would be left believing
    /// it happened.
    @discardableResult
    public func convertToThread(root: Int64, ids: [Int64]) -> Bool {
        guard root > 0, !ids.isEmpty, key != nil, let socket, socket.isLive else { return false }
        var payload = MessagePayload(type: "threadconvert",
                                     name: myScreenName,
                                     ts: Int64(Date().timeIntervalSince1970 * 1000))
        payload.root = root
        payload.ids = Array(ids.prefix(Self.maxConvertIDs))
        if !myUserId.isEmpty { payload.uid = myUserId }
        // The guard above IS the check: the encrypt + write happen off-main and
        // report nothing back, exactly as every other send here does.
        encryptAndSend(payload, via: socket)
        return true
    }

    /// Fold one convert event (live or from history). The claim map is the
    /// state; where each message renders is derived from it on every publish,
    /// so folds in any order — and repeated folds of the same event — settle on
    /// the same feed. `at` is the convert MESSAGE's own server id, which is the
    /// tie-break between two people converting overlapping chains.
    func applyConvertEvent(_ p: MessagePayload, at: Int64) {
        // Tamper-evidence, like every other live payload — and like the SAME
        // event arriving in a history page, which gossips via `stored`. Before
        // the guards below: a malformed conversion is still a message that
        // reached us, and its chain head still counts.
        noteGossip(p, own: p.uid == myUserId)
        guard p.isThreadConvertEvent, let root = p.root, let ids = p.ids else { return }
        guard Self.claimConverts(&converts, root: root, ids: ids, at: at) else { return }
        var list = messages
        refreshRollup(&list)
        messages = list
    }

    /// Delete your own message. The server verifies authorship; the "delete"
    /// broadcast removes it from every feed, ours included.
    public func deleteMessage(_ id: Int64) {
        sendFrame(ActionFrame(type: "delete", thread_id: threadID, message_id: id))
    }

    /// Edit your own message (within the 15-minute window — server-enforced).
    /// Re-encrypts {…raw, text} like the web, so attachments and the reply
    /// reference survive the rewrite. Returns false on a down socket.
    public func edit(_ id: Int64, text: String) -> Bool {
        guard let key, let socket, socket.isLive,
              let m = messages.first(where: { $0.id == id }) else { return false }
        var raw = m.raw
        raw.text = emojify(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !(raw.text ?? "").isEmpty else { return false }
        let tid = threadID
        let edited = raw
        enqueueOffMain {
            guard let blob = try? key.encryptJSON(edited),
                  let data = try? JSONEncoder().encode(ActionFrame(
                      type: "edit", thread_id: tid, message_id: id, blob: blob)),
                  let json = String(data: data, encoding: .utf8) else { return }
            socket.send(json)
        }
        return true
    }

    private struct OutFrame: Encodable {
        let type = "msg"
        let thread_id: String
        let blob: String
    }

    /// Encrypt and send a message — the first native write path. Returns false
    /// (and sends nothing) when the socket is down or encryption is impossible,
    /// so the composer keeps the typed text to resend, like the web's.
    public func send(_ text: String, attachments: [Attachment] = [],
                     replyTo: ReplyRef? = nil) -> Bool {
        // Shortcodes interpolate at send time (emoji.js emojify), so the
        // ciphertext stores the real glyph and renders everywhere.
        let trimmed = emojify(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty || !attachments.isEmpty, key != nil,
              let socket, socket.isLive else { return false }
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        var payload = Outgoing(text: trimmed, name: myScreenName, ts: ts)
        if !myUserId.isEmpty { payload.uid = myUserId }
        if !attachments.isEmpty { payload.attachments = attachments }
        payload.replyTo = replyTo
        payload._ckpt = integrity?.gossipOut() // tamper-evidence gossip (inside the ciphertext)
        // Optimistic send (web parity — shell.js): show the message immediately as
        // a pending copy stamped with a client id, then let the hub's broadcast —
        // which carries the same _cid back — upgrade it in place. Do it before the
        // send so it lands with no round-trip wait.
        let cid = UUID().uuidString
        payload._cid = cid
        foldOptimisticSend(cid: cid, text: trimmed, ts: ts,
                           attachments: attachments, replyTo: replyTo)
        // The hub stores + broadcasts to everyone including us; that echo folds
        // over this optimistic copy (matched on _cid), replacing it silently.
        encryptAndSend(payload, via: socket)
        typingBeat(active: false) // a send clears the indicator now
        return true
    }

    /// Send over REST — the share extension has no WebSocket. Same encrypted
    /// payload as send(); the hub still broadcasts to every member.
    public func sendViaREST(_ text: String, attachments: [Attachment]) async -> Bool {
        guard let key, let base = instance.baseURL,
              !text.isEmpty || !attachments.isEmpty else { return false }
        var payload = Outgoing(text: emojify(text), name: myScreenName,
                               ts: Int64(Date().timeIntervalSince1970 * 1000))
        if !myUserId.isEmpty { payload.uid = myUserId }
        if !attachments.isEmpty { payload.attachments = attachments }
        payload._ckpt = integrity?.gossipOut()
        let sendable = payload
        guard let blob = await Task.detached(priority: .userInitiated,
                                             operation: { try? key.encryptJSON(sendable) }).value,
              var comps = URLComponents(url: base.appending(path: "api/messages"),
                                        resolvingAgainstBaseURL: false) else { return false }
        comps.queryItems = [URLQueryItem(name: "token", value: instance.deviceToken)]
        guard let url = comps.url,
              let body = try? JSONSerialization.data(withJSONObject:
                  ["thread_id": threadID, "blob": blob]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode < 300
    }

    private func loadHistory(_ api: LChatAPI) async {
        loadingHistory = true
        // The perceived "open a chat" latency: store render + fetch + fold.
        let span = Perf.begin("feed.openThread", slowMs: 1500)
        defer {
            loadingHistory = false
            lastHistoryLoad = Date()
            span.end("\(messages.count) messages")
        }
        // INSTANT open: the local store (decrypted once, at ingest) renders
        // before the network answers; the fetch below then converges by
        // upsert. Cold threads just wait for the fetch as before.
        if messages.isEmpty {
            let cached = await MessageStore.shared.page(instance: instance.id, thread: threadID)
            if !cached.isEmpty, messages.isEmpty {
                publishStored(cached)
                // Only mark ready if something actually rendered: rows stored
                // before a projection existed (app-thread events) can filter
                // to NOTHING, and ready-but-empty is a blank chat.
                if !messages.isEmpty {
                    ready = true
                    lastOlderLoad = Date()
                }
            }
        }
        let rows = await api.messages(thread: threadID, after: 0)
        await foldPageDetached(rows)
        ready = true
        // Start the scroll-back cooldown NOW: the top row materialises during
        // this very layout pass (before the pin-to-bottom runs), and an
        // immediate loadOlder would anchor the view at the top instead.
        lastOlderLoad = Date()
        status = "\(messages.count) messages"
    }

    /// Fold the previous page of history (the web's scroll-back). Idempotent
    /// (fold upserts by id) and self-limiting: an empty page marks the thread
    /// exhausted, and a cooldown stops the prepend itself re-triggering the
    /// materialisation-based trigger (which once cascaded the entire history
    /// into the list in one go).
    public func loadOlder() async {
        guard ready, !loadingOlder, !exhausted, let api,
              Date().timeIntervalSince(lastOlderLoad) > 0.5,
              let oldest = messages.first?.id else { return }
        loadingOlder = true
        // The scroll-back stall's fold half (#1211): fetch + decrypt + merge.
        // The layout storm the publish triggers lands in the frames AFTER this
        // span — the hitch recorder owns that side; adjacency in the ledger
        // ties them together.
        let span = Perf.begin("feed.loadOlder", slowMs: 1000)
        var folded = 0
        defer {
            loadingOlder = false
            lastOlderLoad = Date()
            span.end("\(folded) rows")
        }
        let rows = await api.messagesBefore(thread: threadID, before: oldest)
        guard !rows.isEmpty else {
            // 🤖 Inside a range a trim dropped, an empty answer is far more
            // likely offline than the true start of the chat — fall back to
            // what the store holds for that range rather than marking a
            // trimmed chat "beginning of chat" at its window's edge. Network
            // FIRST, not the store: live edits/reactions to a message that
            // isn't loaded never reach the store, so trimmed rows read back
            // from disk can be stale; the server's page carries their current
            // state. Nothing renderable there (a page of conversions, a wiped
            // store) falls through to "beginning of chat" as before.
            if let floor = storeFloor, oldest > floor {
                folded = await foldStoredOlder(before: oldest, floor: floor)
                if folded > 0 {
                    status = "\(messages.count) messages"
                    return
                }
            }
            storeFloor = nil
            exhausted = true
            status = "beginning of chat · \(messages.count) messages"
            return
        }
        folded = rows.count
        await foldPageDetached(rows)
        status = "\(messages.count) messages"
    }

    // 🤖 One scroll-back page from the local store, limited to the trimmed
    // range (FeedTrim.withinTrimmedRange). Merges like catchUpFromStore —
    // rows already held are left alone — and returns how many messages it
    // added (0 = let the network answer instead).
    private func foldStoredOlder(before oldest: Int64, floor: Int64) async -> Int {
        let stored = await MessageStore.shared.page(instance: instance.id, thread: threadID,
                                                    before: oldest, limit: 100)
        let rows = FeedTrim.withinTrimmedRange(stored, floor: floor)
        let beforeConverts = converts
        claimStoredConverts(rows)
        var list = messages
        let known = Set(list.map(\.id))
        var added = 0
        for s in rows where !known.contains(s.id) {
            guard let msg = viewMessage(s) else { continue }
            list.append(msg)
            added += 1
        }
        guard added > 0 || converts != beforeConverts else { return 0 }
        list.sort { $0.id < $1.id }
        // The FULL rollup: a prepended page can load roots (and conversion
        // members) for replies already held — no incremental pass covers that.
        refreshRollup(&list)
        messages = list
        return added
    }

    /// 🤖 Register (or release) a reason the loaded history must not be
    /// trimmed — a mounted Mac feed, a Mac reader's saved scroll anchor, an
    /// open reply-thread view. `key` is the caller's own; releasing a key
    /// that isn't held is a no-op.
    public func setTrimHold(_ key: String, _ held: Bool) {
        if held { trimHolds.insert(key) } else { trimHolds.remove(key) }
    }

    /// 🤖 Drop history beyond the trim window (FeedTrim) when nothing needs
    /// it — the platform feeds call this when the reader is verifiably at the
    /// bottom (iOS: scroll settled on the tail; Mac: the feed parking with no
    /// saved anchor). Returns whether anything was dropped.
    ///
    /// Leaves the order-independent fold state alone on purpose: conversion
    /// claims, group-app events and revealed-muted ids must still apply when
    /// the dropped rows page back in. Only queued app projections below the
    /// boundary go — one landing later would fold under its old id, below
    /// the window, with a gap above it.
    @discardableResult
    public func trimHistoryIfIdle() -> Bool {
        let gate = FeedTrim.Gate(ready: ready, loadingOlder: loadingOlder,
                                 loadingHistory: loadingHistory,
                                 pagingBack: pageBackDepth > 0,
                                 projecting: projectionTask != nil,
                                 holds: trimHolds.count)
        guard gate.isIdle,
              let oldOldest = messages.first(where: { !$0.pending })?.id,
              var list = FeedTrim.trimmed(messages),
              let boundary = list.first(where: { !$0.pending })?.id else { return false }
        storeFloor = min(storeFloor ?? oldOldest, oldOldest)
        pendingProjection = pendingProjection.filter { $0.key >= boundary }
        // The FULL rollup, deliberately: dropping rows changes which roots
        // and conversions are loaded, so no incremental rollup may be
        // trusted after a trim — every tally and movedTo is re-derived.
        refreshRollup(&list)
        messages = list
        // There IS more above now, whatever the old page said.
        exhausted = false
        status = "\(messages.count) messages"
        return true
    }

    /// What a jump found when it went looking for its target — three genuinely
    /// different answers, because "gone" is final and "capped" means keep
    /// scrolling. Mirrors the web's pageBackTo return.
    public enum JumpReach: Sendable { case found, gone, capped }

    /// How many history pages ONE jump walks back looking for its target. A
    /// message thousands back is a scroll, not a jump — and an unbounded walk
    /// would pull an entire history into memory on a stray tap.
    ///
    /// PINNED to the web's PAGE_BACK_CAP (chat.js): both fetch the server's
    /// 100-row default page — native by passing no `limit`, web by asking for
    /// 100 — so one jump reaches ~800 messages on every platform and the same
    /// message can't answer "capped" here and land there.
    private static let jumpPageCap = 8

    /// How long loadOlder's own cooldown runs (see its guard). Waited out
    /// deliberately in pageBack rather than discovered by burning a call.
    private static let olderCooldown: UInt64 = 550_000_000

    /// How many of a walk's passes a target ABOVE the loaded window may spend
    /// simply WAITING to arrive (see pageBack). Four cooldowns ≈ two seconds —
    /// generous for a row the notification extension already filed to disk,
    /// and short enough that a genuinely unreachable target still gets its
    /// answer inside one walk.
    private static let arrivalWaitPasses = 4

    /// Page history backward until message `id` is in the loaded window.
    ///
    /// The native twin of the web's `pageBackTo`, and the fix for a jump whose
    /// target simply isn't loaded — a quote card above a plain reply whose
    /// parent is older than the loaded page (the DEFAULT for every reply in
    /// existing history, none of which carries the thread flag), a search hit,
    /// a notification. Without it those taps did nothing at all.
    ///
    /// **Terminates, always.** At most `jumpPageCap` iterations, and each one
    /// either returns or must make progress: the target turning up returns
    /// `.found`; a loaded window that starts BELOW the target without holding
    /// it returns `.gone` (pages are contiguous, so the message was deleted);
    /// `exhausted` (an empty page — the start of history) returns `.gone`; and
    /// a pass that leaves the oldest loaded id unmoved gives up rather than
    /// spinning.
    ///
    /// `loadOlder()` re-arms its own half-second cooldown in a `defer`, so a
    /// call made straight after a successful page is a GUARANTEED no-op. The
    /// wait is therefore taken up front on every pass but the first — burning
    /// a call to discover it, then sleeping anyway, cost an 8-page walk about
    /// four extra seconds. The first pass skips the wait (the cooldown is
    /// usually idle) and retries once if it turns out not to be, which is the
    /// case where the reader had just scroll-loaded.
    ///
    /// One kind of target is NOT a history question: a message ABOVE the
    /// loaded window. A notification tap knows its message id from the banner
    /// and can land before this model has folded the row — the store catch-up
    /// (or the socket's re-pull) brings it in a beat later. Page contiguity
    /// only reasons about messages BELOW the window, so the `.gone` verdict
    /// would be a flat lie there: "that message isn't available any more"
    /// about one that is arriving as we speak. Such a target waits instead,
    /// for a few passes of the same budget.
    public func pageBack(to id: Int64) async -> JumpReach {
        guard id > 0 else { return .gone }
        // 🤖 A walk in flight blocks the history trim (trimHistoryIfIdle):
        // every early return below releases it.
        pageBackDepth += 1
        defer { pageBackDepth -= 1 }
        var waited = 0
        for pass in 0..<Self.jumpPageCap {
            if messages.contains(where: { $0.id == id }) { return .found }
            // Above every real row = still arriving; wait rather than page.
            // Measured against the newest SERVER row: our own unconfirmed
            // sends carry synthetic ids above all of them (pendingIDBase) and
            // would otherwise make every target look like settled history.
            if id > (messages.last(where: { !$0.pending })?.id ?? 0),
               waited < Self.arrivalWaitPasses {
                waited += 1
                try? await Task.sleep(nanoseconds: Self.olderCooldown)
                continue
            }
            guard let oldest = messages.first?.id else { return .gone }
            if oldest < id || exhausted { return .gone }
            if pass > 0 { try? await Task.sleep(nanoseconds: Self.olderCooldown) }
            await loadOlder()
            if pass == 0, messages.first?.id == oldest, !exhausted {
                try? await Task.sleep(nanoseconds: Self.olderCooldown)
                await loadOlder()
            }
            if messages.first?.id == oldest { return exhausted ? .gone : .capped }
        }
        return messages.contains(where: { $0.id == id }) ? .found : .capped
    }

    /// The inline wording for a jump that couldn't land — one string, so web,
    /// Mac and iOS say the same thing. nil for `.found` (nothing to say).
    nonisolated public static func jumpReachNote(_ reach: JumpReach) -> String? {
        switch reach {
        case .found: return nil
        case .capped: return "That message is further back than this jump reaches — keep scrolling up for it."
        case .gone: return "That message isn't available any more."
        }
    }

    // A 200-message page is 200 AES-GCM opens + JSON
    // decodes + Message builds — done on the main actor (this class's home)
    // it froze the UI on open, worst on long chats and the prewarm burst.
    // The whole page builds detached; main only merges (dictionary upsert,
    // ONE sort — per-message fold was a linear search + full re-sort EACH,
    // the length-scaled stall).
    // Map a stored (already-decrypted) page into view messages and publish.
    private func publishStored(_ stored: [MessageStore.StoredMessage]) {
        claimStoredConverts(stored)
        var list: [Message] = stored.compactMap(viewMessage)
        refreshRollup(&list)
        messages = list
    }

    // Conversions ("Convert to thread") reach the store like any other row —
    // they're ordinary messages — but render as nothing, so viewMessage drops
    // them. Fold their claims before the list publishes and a cold open from
    // disk shows a converted chain already tucked into its thread, rather than
    // inline for the moment before the network page re-folds it.
    private func claimStoredConverts(_ stored: [MessageStore.StoredMessage]) {
        for s in stored where s.payload.isThreadConvertEvent {
            guard let root = s.payload.root, let ids = s.payload.ids else { continue }
            Self.claimConverts(&converts, root: root, ids: ids, at: s.id)
        }
    }

    // One stored row → one view message (nil for non-chat payloads).
    private func viewMessage(_ s: MessageStore.StoredMessage) -> Message? {
        guard s.payload.isRenderableChat else { return nil }
        let p = s.payload
        let mine = p.uid.map { !myUserId.isEmpty && $0 == myUserId }
            ?? (!myScreenName.isEmpty && p.name == myScreenName)
        return Message(id: s.id, name: p.name ?? "", text: p.text ?? "",
                       mine: mine, at: s.at, action: p.action ?? false,
                       edited: s.edited, attachments: p.attachments ?? [],
                       reply: p.replyTo, reactions: s.reactions, raw: p)
    }

    /// Merge store rows this model never folded live. The NSE ingests pushed
    /// messages (and background refresh syncs) while the app is suspended —
    /// its sockets down, parked models frozen — so re-attaching a parked model
    /// (NativeFeedModelCache) or foregrounding pulls those rows from disk and
    /// the tapped chat is caught up instantly; the socket's history re-pull
    /// then converges reactions/edits. Rows already in memory are left alone
    /// (the live fold's state is richer than an NSE row).
    public func catchUpFromStore() async {
        guard ready else { return } // the initial load reads the store itself
        let stored = await MessageStore.shared.page(instance: instance.id, thread: threadID)
        var list = messages
        let known = Set(list.map(\.id))
        // 🤖 Trimmed (storeFloor set): the store's page reaches below what we
        // hold, and those rows are the trimmed history, not missed arrivals —
        // scroll-back re-reads them. Untrimmed admits everything, as before.
        let oldestLoaded = storeFloor == nil ? nil : list.first(where: { !$0.pending })?.id
        var changed = false
        for s in stored where !known.contains(s.id)
            && FeedTrim.catchUpAdmits(s.id, oldestLoaded: oldestLoaded) {
            guard let msg = viewMessage(s) else { continue }
            list.append(msg)
            changed = true
        }
        // A conversion the NSE or a background sync stored while we were
        // suspended counts as a change too, even when no new message came with
        // it: it moves messages already on screen.
        let before = converts
        claimStoredConverts(stored)
        if converts != before { changed = true }
        guard changed else { return }
        list.sort { $0.id < $1.id }
        refreshRollup(&list)
        messages = list
    }

    /// The message ids a fetched page's delete tombstones evict (#582): each
    /// tombstone row is the stored form of the live "delete" frame, for
    /// clients that were offline when it fired. Pure (hence nonisolated) —
    /// shared with BackgroundSync and pinned by the tombstone_delete vector.
    nonisolated public static func tombstoneEvictions(_ rows: [ServerMessage]) -> [Int64] {
        rows.compactMap { row in
            guard let t = row.tombstone_of, t > 0 else { return nil }
            return t
        }
    }

    private func foldPageDetached(_ rows: [ServerMessage]) async {
        guard let key else { return }
        // Deletes that happened while this device was away: evict before the
        // fold, mirroring the live "delete" frame (list, group-app events,
        // store) — minus its implosion animation; a reconcile is silent.
        let evict = Self.tombstoneEvictions(rows)
        if !evict.isEmpty {
            var pruned = messages
            pruned.removeAll { evict.contains($0.id) }
            if pruned.count != messages.count {
                refreshRollup(&pruned)
                messages = pruned
            }
            var unfolded = false
            for id in evict where groupAppsEvents.removeValue(forKey: id) != nil { unfolded = true }
            if unfolded { recomputeGroupApps() }
            let instanceID = instance.id
            let tid = threadID
            Task.detached(priority: .utility) {
                for id in evict {
                    await MessageStore.shared.delete(instance: instanceID, thread: tid, id: id)
                }
            }
        }
        let myUserId = self.myUserId
        let screenName = self.myScreenName
        let wantGroupApps = threadKind == "group"
        let foldSpan = Perf.begin("feed.foldPage", slowMs: 250)
        let (fresh, stored, appEvents, reactionRows, convertRows, unprojectedRows):
            ([Message], [MessageStore.StoredMessage],
             [(Int64, GroupApps.Event)], [MessagePayload], [(Int64, MessagePayload)],
             [(Int64, Int64, AppChatProjection.UnprojectedAppEvent)]) =
            await Task.detached(priority: .userInitiated) {
            var out: [Message] = []
            var toStore: [MessageStore.StoredMessage] = []
            var events: [(Int64, GroupApps.Event)] = []
            var reacts: [MessagePayload] = []
            var converted: [(Int64, MessagePayload)] = []
            var unproj: [(Int64, Int64, AppChatProjection.UnprojectedAppEvent)] = []
            for row in rows {
                if (row.tombstone_of ?? 0) > 0 { continue } // evicted above; empty blob, nothing to fold
                if wantGroupApps, let e = Self.groupAppsEvent(row.blob, key: key) {
                    events.append((row.id, e))
                }
                // Reaction and conversion events live in history as ordinary
                // encrypted rows. ONE decrypt for both questions (and the
                // renderable projection below re-reads the blob only for rows
                // that are neither) — this loop is the one Perf watches, and
                // every extra decrypt here is paid per row of every page.
                let event = try? key.decryptJSON(MessagePayload.self, blob: row.blob)
                // Collected in row order (chronological) and folded after the
                // page's messages have merged.
                if let p = event, p.isReactionEvent {
                    reacts.append(p)
                    continue
                }
                // A conversion renders as nothing, so it's kept for its claims —
                // and mirrored to the store, so a cold open from disk shows a
                // converted chain already in its thread instead of inline for
                // the moment before the network page re-folds it.
                if let p = event, p.isThreadConvertEvent {
                    converted.append((row.id, p))
                    toStore.append(.init(id: row.id, at: row.created_at, edited: false,
                                         reactions: [], payload: p))
                    continue
                }
                guard let p = Self.renderable(row.blob, key: key, group: wantGroupApps,
                                              myUserId: myUserId)
                else {
                    // An app event with no built-in projection: stash it for
                    // the app-host query (docs/native-apps.md phase 5) — the
                    // web engine answers with the app's own chat line, or
                    // null (silent, exactly as it folds today).
                    if let ev = AppChatProjection.unprojected(row.blob, key: key) {
                        unproj.append((row.id, row.created_at, ev))
                    }
                    continue
                }
                toStore.append(.init(id: row.id, at: row.created_at,
                                     edited: (row.edited_at ?? 0) > 0,
                                     reactions: [], payload: p))
                guard p.isRenderableChat else { continue }
                let mine = p.uid.map { !myUserId.isEmpty && $0 == myUserId }
                    ?? (!screenName.isEmpty && p.name == screenName)
                out.append(Message(id: row.id, name: p.name ?? "", text: p.text ?? "",
                                   mine: mine, at: row.created_at,
                                   action: p.action ?? false,
                                   edited: (row.edited_at ?? 0) > 0,
                                   attachments: p.attachments ?? [], reply: p.replyTo,
                                   reactions: [], raw: p))
            }
            return (out, toStore, events, reacts, converted, unproj)
        }.value
        foldSpan.end("\(rows.count) rows")
        // Tamper-evidence (history): compare gossip from every message + reaction
        // this page decrypted — the server can route forged messages via
        // catch-up, so history must count too, not just live frames.
        if let integrity {
            // One coalesced save for the whole page — gossipIn otherwise writes
            // UserDefaults once per message (see IntegrityMonitor.withCoalescedSave).
            integrity.withCoalescedSave {
                for s in stored { noteGossip(s.payload, own: s.payload.uid == myUserId) }
                for p in reactionRows { noteGossip(p, own: p.uid == myUserId) }
            }
        }
        if !appEvents.isEmpty {
            for (id, e) in appEvents { groupAppsEvents[id] = e }
            recomputeGroupApps()
        }
        let instanceID = instance.id
        let tid = threadID
        Task.detached(priority: .utility) {
            await MessageStore.shared.upsert(instance: instanceID, thread: tid, stored)
        }
        var list = messages
        var indexByID = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, $0) })
        for var msg in fresh {
            if let i = indexByID[msg.id] {
                // Page rows carry no tally — reactions fold from events below.
                // Keep whatever this model already folded (the keyed fold makes
                // the page's events re-apply idempotently on top).
                msg.reactionEvents = list[i].reactionEvents
                msg.reactions = list[i].reactions
                if !msg.edited { msg.edited = list[i].edited }
                msg.originID = list[i].originID // keep the row (see viewID)
                list[i] = msg
            } else {
                list.append(msg)
                indexByID[msg.id] = list.count - 1
            }
        }
        // Fold the page's reaction events into their targets, then mirror the
        // touched tallies so a reopened chat renders them from disk. Events
        // whose target is outside the loaded window are dropped, like the web.
        var touched: [Int64] = []
        for p in reactionRows {
            guard let sid = p.targetSid, let i = indexByID[sid] else { continue }
            if Self.foldReaction(p, into: &list[i], me: myUserId), !touched.contains(sid) {
                touched.append(sid)
            }
        }
        if !touched.isEmpty {
            let tallies = touched.map { sid in (sid, list[indexByID[sid]!].reactions) }
            Task.detached(priority: .utility) {
                for (sid, tally) in tallies {
                    await MessageStore.shared.updateReactions(instance: instanceID, thread: tid,
                                                              id: sid, tally)
                }
            }
        }
        // The page's conversions, before the rollup that projects them: the
        // claim map is order-independent, so a page carrying a conversion whose
        // members are still further back settles the same way when they land.
        for (id, p) in convertRows {
            guard let root = p.root, let ids = p.ids else { continue }
            Self.claimConverts(&converts, root: root, ids: ids, at: id)
        }
        list.sort { $0.id < $1.id }
        refreshRollup(&list)
        messages = list
        noteUnprojected(unprojectedRows)
    }

    private func apply(_ frame: ChatSocket.Frame) {
        guard frame.thread_id == threadID else { return }
        switch frame.type {
        case "msg":
            // Ephemeral frames are relay-only presence — fold typing beats,
            // render nothing.
            if frame.ephemeral == true {
                if let blob = frame.blob { foldTypingBlob(blob) }
                return
            }
            guard let id = frame.id, let blob = frame.blob, let key else { return }
            let at = frame.created_at ?? 0
            let wantGroupApps = threadKind == "group"
            let myUserId = self.myUserId // captured — the decrypt closure runs off-main
            // A stored frame is an encrypted reaction event, a conversion, or a
            // chat/app message (with an optional group-apps projection) —
            // decrypt off-main either way, then fold the right shape on main.
            decryptThenFold({ () -> InboundStored? in
                let event = try? key.decryptJSON(MessagePayload.self, blob: blob)
                if let p = event, p.isReactionEvent { return .reaction(p) }
                if let p = event, p.isThreadConvertEvent { return .convert(p) }
                let payload = Self.renderable(blob, key: key, group: wantGroupApps,
                                              myUserId: myUserId)
                return .message(payload,
                                wantGroupApps ? Self.groupAppsEvent(blob, key: key) : nil,
                                payload == nil ? AppChatProjection.unprojected(blob, key: key) : nil)
            }) { model, inbound in
                switch inbound {
                case .reaction(let p):
                    model.applyReactionEvent(p)
                case .convert(let p):
                    // The frame's own id is the tie-break between overlapping
                    // conversions — never the payload's, which anyone could
                    // make up.
                    model.applyConvertEvent(p, at: id)
                    model.storeMirror(.init(id: id, at: at, edited: false,
                                            reactions: [], payload: p))
                case .message(let payload, let groupApps, let unprojected):
                    model.foldDecrypted(id: id, at: at, payload: payload,
                                        edited: false, reactions: [])
                    if let e = groupApps { model.foldGroupAppsEvent(id: id, e) }
                    if let ev = unprojected { model.noteUnprojected([(id, at, ev)]) }
                }
            }
        case "typing":
            // The dedicated relay frame — legacy-client compat only; everything
            // current (web, native, both bot sidecars) sends the chat.typing
            // ephemeral instead. Same payload, so fold it the same way.
            if let blob = frame.blob { foldTypingBlob(blob) }
        case "edit":
            guard let id = frame.id, let blob = frame.blob, let key else { return }
            decryptThenFold({ (try? key.decryptJSON(MessagePayload.self, blob: blob))?.asSent }) { model, p in
                // 🤖 Searched from the end (edits land on recent messages) and
                // written back ONCE: three field writes straight into the
                // @Published array were three publishes, each re-running the
                // didSet's feed derivation and invalidating every observer.
                // An edit never touches id/reply/movedTo/pending — all the
                // rollup reads — so it needs none.
                guard let i = model.messages.lastIndex(where: { $0.id == id }) else { return }
                var m = model.messages[i]
                m.text = p.text ?? ""
                m.edited = true
                // Keep the source payload current too — edit() re-encrypts from
                // it and reply snippets quote it; a stale raw silently reverted
                // a second edit back to the pre-first-edit text.
                m.raw = p
                model.pendingFeedChange = .updated([m.viewID])
                model.messages[i] = m
                model.storeMirror(.init(id: id, at: m.at, edited: true,
                                        reactions: m.reactions, payload: p))
            }
        case "delete":
            guard let id = frame.id else { return }
            // A deleted groupapps event un-folds like the web's refold-on-delete.
            if groupAppsEvents.removeValue(forKey: id) != nil { recomputeGroupApps() }
            var list = messages
            var gone: [Message] = []
            list.removeAll { m in
                guard m.id == id else { return false }
                gone.append(m)
                return true
            }
            // 🤖 Not loaded (or already gone): nothing to publish — the store
            // delete below still runs.
            if !gone.isEmpty {
                refreshRollup(&list, after: gone.count == 1 ? .removed(gone[0]) : .all)
                // The implosion: rows carry a scale+fade removal transition, and
                // deletes are the one mutation that publishes inside an animation
                // (arrivals/prepends stay unanimated by design).
                withAnimation(.easeIn(duration: 0.22)) { messages = list }
            }
            let instanceID = instance.id
            let tid = threadID
            Task.detached(priority: .utility) {
                await MessageStore.shared.delete(instance: instanceID, thread: tid, id: id)
            }
        case "dm_closed", "dm_reopened":
            // Either side ended (or revived) this DM (issue #578) — the open
            // pane swaps between composer and closed banner live, the web's
            // renderActiveSurfaces on these frames. The sidebar row rides the
            // store's socket separately.
            dmClosed = frame.type == "dm_closed"
        default:
            break // presence/read ride the store's socket; unknown types ignored
        }
    }

    // What a stored "msg" frame decrypts to: a reaction event folds into its
    // target's tally, a conversion into the claim map that moves an inline
    // chain into a thread; anything else is a message (or app-event
    // projection), possibly carrying a group-apps event alongside.
    private enum InboundStored: Sendable {
        case reaction(MessagePayload)
        case convert(MessagePayload)
        case message(MessagePayload?, GroupApps.Event?, AppChatProjection.UnprojectedAppEvent?)
    }

    // Fold one reaction event into a message and re-derive its rendered tally
    // (per-emoji count + mine, emoji-sorted — chat.js's derived array; the
    // chat.json vectors pin the shape). Keyed by (emoji, uid): the latest
    // event wins, so echoes and history re-pulls fold idempotently. Returns
    // false when the event is malformed, targets another message, or removes
    // a reaction that was never folded.
    nonisolated static func foldReaction(_ p: MessagePayload, into m: inout Message,
                                         me: String) -> Bool {
        guard p.isReactionEvent, let emoji = p.emoji, let on = p.on,
              let uid = p.uid, p.targetSid == m.id else { return false }
        if let j = m.reactionEvents.firstIndex(where: { $0.emoji == emoji && $0.uid == uid }) {
            m.reactionEvents[j].on = on
            m.reactionEvents[j].ts = p.ts
        } else if on {
            m.reactionEvents.append(ReactionEvent(emoji: emoji, uid: uid, on: true, ts: p.ts))
        } else {
            return false
        }
        var reactors: [String: [String]] = [:]
        for ev in m.reactionEvents where ev.on {
            reactors[ev.emoji, default: []].append(ev.uid)
        }
        m.reactions = reactors.keys.sorted().map {
            Reaction(emoji: $0, count: reactors[$0]!.count,
                     mine: !me.isEmpty && reactors[$0]!.contains(me))
        }
        return true
    }

    /// Fold a live reaction event (or the local optimistic copy) into the
    /// target message, and mirror the derived tally into the local store so a
    /// reopened chat renders it from disk.
    private func applyReactionEvent(_ payload: MessagePayload) {
        noteGossip(payload, own: payload.uid == myUserId) // tamper-evidence (live reactions)
        guard let sid = payload.targetSid,
              let i = messages.lastIndex(where: { $0.id == sid }) else { return }
        var m = messages[i]
        guard Self.foldReaction(payload, into: &m, me: myUserId) else { return }
        pendingFeedChange = .updated([m.viewID])
        messages[i] = m
        let tally = m.reactions
        let instanceID = instance.id
        let tid = threadID
        Task.detached(priority: .utility) {
            await MessageStore.shared.updateReactions(instance: instanceID, thread: tid,
                                                      id: sid, tally)
        }
    }

    // ---- typing (the web's chat.typing beats) ------------------------------

    private struct TypingPayload: Decodable, Sendable {
        let type: String?
        let name: String?
        let uid: String?
        let expiry: Double?
    }

    // A beat arrives for every keystroke burst of every other member — decrypt
    // it off main like any other frame, then fold the plaintext here.
    private func foldTypingBlob(_ blob: String) {
        guard let key else { return }
        decryptThenFold({ try? key.decryptJSON(TypingPayload.self, blob: blob) }) { model, p in
            model.foldTyping(p)
        }
    }

    // Fold one beat, mirroring chat.js: skip our own (uid, else name), clamp
    // expiry to 0…60s, 0 removes; a sweep timer retires stale names.
    private func foldTyping(_ p: TypingPayload) {
        guard p.type == "chat.typing", let name = p.name, !name.isEmpty else { return }
        if let uid = p.uid, !myUserId.isEmpty {
            if uid == myUserId { return }
        } else if !myScreenName.isEmpty, name == myScreenName {
            return
        }
        let secs = min(max(p.expiry ?? 0, 0), 60)
        if secs == 0 {
            typingExpiry.removeValue(forKey: name)
        } else {
            typingExpiry[name] = Date().addingTimeInterval(secs)
        }
        refreshTyping()
        typingSweep?.invalidate()
        if !typingExpiry.isEmpty {
            typingSweep = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshTyping() }
            }
        }
    }

    private func refreshTyping() {
        let now = Date()
        typingExpiry = typingExpiry.filter { $0.value > now }
        let names = typingExpiry.keys.sorted()
        if names != typing { typing = names }
        if typingExpiry.isEmpty {
            typingSweep?.invalidate()
            typingSweep = nil
        }
    }

    private struct TypingOut: Encodable {
        let type = "chat.typing"
        let name: String
        let ts: Int64
        var uid: String?
        let expiry: Int
    }

    /// Composer keystroke plumbing (chat.js's beats): call with `true` on
    /// every keystroke while there's text — a beat goes out at most every 10s,
    /// each carrying a 15s expiry — and `false` when the draft empties or a
    /// message sends, which clears the indicator immediately for everyone.
    public func typingBeat(active: Bool) {
        idleTimer?.invalidate()
        if active {
            // Dry-up guard: no keystroke for 10s → clear without waiting for expiry.
            idleTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.typingBeat(active: false) }
            }
            guard Date().timeIntervalSince(lastBeatSent) > 10 else { return }
            sendTypingBeat(expiry: 15)
            beating = true
        } else if beating {
            sendTypingBeat(expiry: 0)
            beating = false
            lastBeatSent = .distantPast
        }
    }

    private func sendTypingBeat(expiry: Int) {
        guard let key, let socket else { return }
        var payload = TypingOut(name: myScreenName,
                                ts: Int64(Date().timeIntervalSince1970 * 1000), expiry: expiry)
        if !myUserId.isEmpty { payload.uid = myUserId }
        lastBeatSent = Date()
        let tid = threadID
        let sendable = payload
        enqueueOffMain {
            guard let blob = try? key.encryptJSON(sendable),
                  let data = try? JSONEncoder().encode(EphemeralFrame(thread_id: tid, blob: blob)),
                  let json = String(data: data, encoding: .utf8) else { return }
            socket.send(json)
        }
    }

    private struct EphemeralFrame: Encodable {
        let type = "msg"
        let thread_id: String
        let blob: String
        let ephemeral = true
    }

    // A live frame's already-decrypted payload folds into the published list
    // (the decrypt happened on the off-main lane), mirrored into the local
    // store.
    private func foldDecrypted(id: Int64, at: Int64, payload: MessagePayload?,
                               edited: Bool, reactions: [Reaction]) {
        noteGossip(payload, own: payload?.uid == myUserId) // tamper-evidence (live)
        // Our own message echoing back: cancel its "sending…" timer — the fold
        // below upgrades the optimistic copy in place (matched on _cid).
        if let c = payload?._cid { clearSlowTimer(c) }
        var list = messages
        let outcome = fold(id: id, at: at, payload: payload,
                           edited: edited, reactions: reactions, into: &list)
        // 🤖 A payload the fold ignores (not renderable chat) changes nothing,
        // so it publishes nothing — every publish re-derives the feed and
        // invalidates every observer.
        if outcome != .ignored {
            let full = refreshRollup(&list, after: outcome.rollupChange)
            pendingFeedChange = Self.feedChange(for: outcome, fullRollup: full, in: list)
            messages = list
        }
        if let payload {
            storeMirror(.init(id: id, at: at, edited: edited,
                              reactions: reactions, payload: payload))
        }
    }

    // Fire-and-forget mirror writes — the store is an actor, so nothing here
    // touches the main thread.
    private func storeMirror(_ m: MessageStore.StoredMessage) {
        let instanceID = instance.id
        let tid = threadID
        Task.detached(priority: .utility) {
            await MessageStore.shared.upsert(instance: instanceID, thread: tid, [m])
        }
    }

    // Fold one already-decrypted payload into a working list (upsert by id —
    // history refetch and the live echo of an already-seen message must not
    // duplicate). Batch callers fold a whole page before publishing once.

    // ---- app-host projection queries (docs/native-apps.md phase 5) --------
    // AppChatProjection is the FAST PATH (schema apps + installs, sync, no
    // flash); every other app event queries the app host — the web engine
    // that owns chatMessage/groupFeedMessage — and its answer folds in as the
    // same synthesized bubble renderable() builds. The platform feed views
    // install the projector (a CommandHost call); without one, unknown
    // events stay silent exactly as before.

    /// Set by the platform feed view: project one decrypted event JSON
    /// (group = a group feed) into its chat line, or nil for silent.
    public var projector: (@MainActor (String, Bool) async -> AppChatProjection.ProjectedLine?)? {
        didSet { fillProjections() }
    }
    private var pendingProjection: [Int64: (at: Int64, ev: AppChatProjection.UnprojectedAppEvent)] = [:]
    private var projectionAsked: Set<Int64> = []
    private var projectionTask: Task<Void, Never>?

    private func noteUnprojected(_ batch: [(Int64, Int64, AppChatProjection.UnprojectedAppEvent)]) {
        var added = false
        for (id, at, ev) in batch where !projectionAsked.contains(id) {
            pendingProjection[id] = (at, ev)
            added = true
        }
        if added { fillProjections() }
    }

    private func fillProjections() {
        guard projectionTask == nil, projector != nil, !pendingProjection.isEmpty else { return }
        projectionTask = Task { @MainActor [weak self] in
            defer { self?.projectionTask = nil }
            let group = self?.threadKind == "group"
            while let self, let projector = self.projector,
                  let (id, item) = self.pendingProjection.min(by: { $0.key < $1.key }) {
                self.pendingProjection.removeValue(forKey: id)
                self.projectionAsked.insert(id)
                guard let line = await projector(item.ev.eventJSON, group),
                      !line.text.isEmpty else { continue }
                // The same synthesized payload renderable() builds: an action
                // line keeps the actor's attribution; a bot bubble wears the
                // app's title. Folding via foldDecrypted also mirrors it into
                // the store, so a reopen renders it without re-querying.
                var text = line.text
                if group, line.action {
                    let you = item.ev.uid == self.myUserId && !self.myUserId.isEmpty
                    text = "\(you ? "You" : (item.ev.name.isEmpty ? "Someone" : item.ev.name)) \(text)"
                }
                let p = MessagePayload(type: "chat",
                                       uid: line.action ? item.ev.uid : nil,
                                       name: line.action ? item.ev.name : line.title,
                                       text: text,
                                       ts: item.ev.ts.map { Int64($0) },
                                       action: line.action,
                                       attachments: nil,
                                       replyTo: nil)
                self.foldDecrypted(id: id, at: item.at, payload: p, edited: false, reactions: [])
            }
        }
    }

    // App-thread events (todo.add, remind.fire, …) aren't type:"chat" — the
    // companion apps' Chat view projects them into chat lines on the web, and
    // this is that projection natively: decode the richer event and synthesize
    // a renderable payload (bot bubble or action line).
    nonisolated public static func renderable(_ blob: String, key: GroupKey,
                                              group: Bool = false,
                                              myUserId: String = "") -> MessagePayload? {
        guard let p = try? key.decryptJSON(MessagePayload.self, blob: blob) else { return nil }
        if p.isRenderableChat { return p.asSent }
        guard let ev = try? key.decryptJSON(AppChatProjection.AppEvent.self, blob: blob),
              let proj = AppChatProjection.project(ev, group: group) else { return nil }
        // A GROUP action line wears its actor in the text itself ("You added
        // “buy milk” to the to-dos") — the web's foldGroupAppEventBubble
        // prefix, mirrored, so the centred native action row (which renders
        // text alone) says who acted. Personal threads keep the terse line.
        var text = proj.text
        if group, proj.action {
            let you = !myUserId.isEmpty && p.uid == myUserId
            text = "\(you ? "You" : (p.name ?? "Someone")) \(text)"
        }
        return MessagePayload(type: "chat",
                              uid: proj.action ? p.uid : nil,
                              name: proj.action ? p.name : AppChatProjection.title(proj.appID),
                              text: text,
                              ts: p.ts,
                              action: proj.action,
                              attachments: nil,
                              replyTo: nil, adminLine: AdminChatLine(ev))
    }

    @discardableResult
    private func fold(id: Int64, at: Int64, payload: MessagePayload?,
                      edited: Bool, reactions: [Reaction], into list: inout [Message],
                      cid: String? = nil, pending: Bool = false) -> FoldOutcome {
        guard let p = payload, p.isRenderableChat else { return .ignored }
        let attachments = p.attachments ?? []
        let text = p.text ?? ""
        // Own-message check mirrors the web (ownMessage in ui.js): uid when the
        // payload carries one, else the screen name (old payloads).
        let mine = p.uid.map { !myUserId.isEmpty && $0 == myUserId }
            ?? (!myScreenName.isEmpty && p.name == myScreenName)
        // The client id to pair on: the explicit optimistic-fold argument, else
        // the one riding in the echo's payload. A confirming echo has pending ==
        // false and reads it from `p._cid`; a fresh optimistic copy passes it in.
        let pairCid = cid ?? p._cid
        var msg = Message(id: id, name: p.name ?? "", text: text, mine: mine, at: at,
                          action: p.action ?? false, edited: edited,
                          attachments: attachments, reply: p.replyTo, reactions: reactions,
                          raw: p)
        msg.cid = pending ? pairCid : nil
        msg.pending = pending
        msg.sentAt = pending ? Int64(Date().timeIntervalSince1970 * 1000) : nil
        return Self.foldOptimistic(msg, pairCid: pairCid, pending: pending, into: &list)
    }

    // 🤖 What one fold did to the working list — enough for the rollup to know
    // whether it may skip its O(n) re-derivation (see rollup(_:claims:after:)).
    enum FoldOutcome: Equatable {
        case ignored         // not renderable chat; the list is untouched
        case inserted(Int)   // a brand-new id, now at this index
        case replaced        // upsert over an existing id (fresh derived fields)
        case upgraded        // a pending copy adopted its echo's server id

        var rollupChange: RollupChange {
            if case .inserted(let i) = self { return .inserted(i) }
            return .all
        }
    }

    // 🤖 The fold keeps `list` sorted by id WITHOUT re-sorting it: every list
    // that reaches here is already ascending (store pages come back ascending,
    // every batch merge sorts once, and this fold preserves the order), so a
    // binary search finds both an existing id and the slot a new one belongs
    // in. Re-sorting the whole list on every live frame was the length-scaled
    // per-message cost. `lowerBound` is the first index whose id is >= `id`;
    // `upperBound` the first whose id is > `id`.
    /// 🤖 The row identity (Message.viewID) of the loaded message with
    /// server id `id` — what a surface scrolls to. `id` itself when it isn't
    /// loaded or was never optimistic. O(log n): `messages` is id-sorted.
    public func viewID(for id: Int64) -> Int64 {
        let i = Self.lowerBound(messages, id: id)
        return i < messages.count && messages[i].id == id ? messages[i].viewID : id
    }

    nonisolated static func lowerBound(_ list: [Message], id: Int64) -> Int {
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].id < id { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    nonisolated static func upperBound(_ list: [Message], id: Int64) -> Int {
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].id <= id { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // The optimistic-send lifecycle on the message list — factored out (nonisolated
    // static, like foldReaction) so the event vectors can drive it directly. Three
    // cases, in order:
    //   • a fresh OPTIMISTIC copy (pending) → appended, sorted last by its synthetic
    //     pending id;
    //   • our own ECHO confirming one (same cid, now a real server id) → the pending
    //     copy is UPGRADED in place: it adopts the server id/time and drops its
    //     pending flags, keeping its row so nothing is destroyed and re-created;
    //   • anything else (another member's message, a history re-pull, a reconnect
    //     replay) → the existing upsert-by-id, which stays idempotent.
    // 🤖 Order is kept by insertion, never a full sort (see lowerBound): the
    // common live frame — newer than everything loaded — is a plain append.
    // Pending copies sit at the tail, so the cid search runs from the end
    // (client ids are unique per send, so first and last match are the same).
    @discardableResult
    nonisolated static func foldOptimistic(_ msg: Message, pairCid: String?,
                                           pending: Bool, into list: inout [Message]) -> FoldOutcome {
        if !pending, let c = pairCid,
           let i = list.lastIndex(where: { $0.cid == c && $0.pending }) {
            var up = list.remove(at: i)
            up.originID = up.viewID   // the row keeps the identity it was shown under
            up.id = msg.id            // adopt the real server id (re-sorts into place)
            up.at = msg.at
            up.pending = false
            up.slow = false
            up.cid = nil
            up.text = msg.text
            up.attachments = msg.attachments
            up.reply = msg.reply
            up.raw = msg.raw
            if !msg.reactions.isEmpty { up.reactions = msg.reactions }
            if msg.edited { up.edited = true }
            // 🤖 After any row already holding that id — where the stable
            // sort this replaced put it (the copy sat at the tail).
            list.insert(up, at: upperBound(list, id: up.id))
            return .upgraded
        }
        if list.last.map({ msg.id > $0.id }) ?? true {
            list.append(msg)
            return .inserted(list.count - 1)
        }
        let i = lowerBound(list, id: msg.id)
        if i < list.count, list[i].id == msg.id {
            // A live echo carries no reactions/edit state — keep what we have
            // unless the refold supplies fresher values.
            var m = msg
            if m.reactions.isEmpty { m.reactions = list[i].reactions }
            if !m.edited { m.edited = list[i].edited }
            // 🤖 A reconnect replay or history re-pull of a message we sent
            // must not hand its row a new identity either (see viewID).
            if m.originID == nil { m.originID = list[i].originID }
            list[i] = m
            return .replaced
        }
        list.insert(msg, at: i)
        return .inserted(i)
    }

    // Pending optimistic copies live above every real server id so they sort to
    // the bottom of the feed until confirmed. 2^62 is unreachable by real
    // (auto-increment) message ids; the counter keeps concurrent pending sends in
    // send order.
    private static let pendingIDBase: Int64 = 1 << 62
    private var pendingIDSeq: Int64 = 0
    // The "still sending" timers, keyed by client id — each flips its copy to the
    // slow state 5s on if the echo hasn't landed. The echo cancels it.
    private var slowTimers: [String: Task<Void, Never>] = [:]

    // Fold our own just-sent message straight into the list as a pending copy
    // (mirrors shell.js optimisticEmit). It shows instantly; its echo upgrades it.
    private func foldOptimisticSend(cid: String, text: String, ts: Int64,
                                    attachments: [Attachment], replyTo: ReplyRef?) {
        let localID = Self.pendingIDBase &+ pendingIDSeq
        pendingIDSeq &+= 1
        var p = MessagePayload()
        p.text = text
        p.name = myScreenName
        p.ts = ts
        if !myUserId.isEmpty { p.uid = myUserId }
        if !attachments.isEmpty { p.attachments = attachments }
        p.replyTo = replyTo
        p._cid = cid
        var list = messages
        let outcome = fold(id: localID, at: ts / 1000, payload: p, edited: false, reactions: [],
                           into: &list, cid: cid, pending: true)
        let full = refreshRollup(&list, after: outcome.rollupChange)
        pendingFeedChange = Self.feedChange(for: outcome, fullRollup: full, in: list)
        messages = list
        // Stay-pending on failure (web parity): we never remove the copy, only
        // surface a delay. After 5s unconfirmed, flip it to the slow state.
        slowTimers[cid] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.markSlow(cid: cid)
        }
    }

    private func markSlow(cid: String) {
        slowTimers[cid] = nil
        guard let i = messages.lastIndex(where: { $0.cid == cid && $0.pending }),
              !messages[i].slow else { return }
        pendingFeedChange = .updated([messages[i].viewID])
        messages[i].slow = true
    }

    // Our own echo has landed (or a confirming path ran) — cancel any slow timer.
    private func clearSlowTimer(_ cid: String) {
        slowTimers[cid]?.cancel()
        slowTimers[cid] = nil
    }

    /// The id of the thread a message BELONGS to, or nil for a message in no
    /// thread. A thread exists only because someone chose "Reply in thread",
    /// so membership is exactly the wire flag: a reply carrying
    /// `replyTo.thread` points DIRECTLY at its thread's root (every thread
    /// send derives its target from the root — threadReplyRef), so this is a
    /// straight read, never a walk. Plain quote replies — the ordinary Reply
    /// verb, and every reply in the history from before the two verbs split —
    /// belong to no thread: an inline chain is conversation in the feed, not
    /// a thread nobody opened. Mirrors chat.js's threadRootOf.
    nonisolated public static func threadRootID(of m: Message) -> Int64? {
        if isThreadOnly(m), let id = m.reply?.id, id > 0 { return id }
        // …or the thread a CONVERSION moved it into (movedTo). The wire flag is
        // read first on purpose: a reply someone composed in a thread belongs
        // to that thread, and no conversion can pull it out of one.
        if let moved = m.movedTo, moved > 0 { return moved }
        return nil
    }

    // ---- converting an inline chain into a thread ---------------------------
    //
    // Reply and Reply in Thread are separate verbs, and every reply in the
    // history from before that split is inline — so a long chain only ever
    // becomes a thread after the fact. The messages can't be rewritten to say
    // so (only their author may edit one, only for fifteen minutes, and it
    // would churn N authorships to change a display rule), so a conversion is
    // its own encrypted event that every client folds, exactly like a reaction.
    // Web twin: chat.js's chat.convert fold. Pinned by the convert_* vectors in
    // test/event-vectors/chat.json.

    /// How many ids one conversion may claim (web twin: MAX_CONVERT_IDS).
    static let maxConvertIDs = 2000

    /// One conversion's claim on a message: the thread it moved into, and the
    /// server id of the CONVERT EVENT that said so (the tie-break).
    public struct ThreadConvert: Equatable, Sendable {
        public let root: Int64
        public let at: Int64
        public init(root: Int64, at: Int64) {
            self.root = root
            self.at = at
        }
    }

    /// Merge one convert event's claims into the map. Two people can convert
    /// overlapping chains, and the same event folds twice routinely (a history
    /// page and the live echo, a reconnect catch-up), so the merge is a pure
    /// function of the SET of events and never of their arrival order: the
    /// OLDEST conversion (lowest `at`) owns a message, and re-folding one
    /// changes nothing. Ties are impossible — `at` is a server message id.
    /// Returns false when nothing changed. Mirrors chat.js's claimConverts.
    ///
    /// `ids` is capped: a hostile client could name thousands in one payload
    /// (the server caps a blob at 64KB and can't read it) and the claim map is
    /// never pruned. The cap is far above any real chain — a conversation with
    /// more than this many inline replies to one message doesn't exist.
    @discardableResult
    nonisolated static func claimConverts(_ claims: inout [Int64: ThreadConvert],
                                          root: Int64, ids: [Int64], at: Int64) -> Bool {
        guard root > 0, at > 0 else { return false }
        var changed = false
        for sid in ids.prefix(maxConvertIDs) {
            guard sid > 0, sid != root else { continue } // a root is never inside its own thread
            if let prev = claims[sid], prev.at <= at { continue } // an older conversion owns it
            claims[sid] = ThreadConvert(root: root, at: at)
            changed = true
        }
        return changed
    }

    /// The claims resolved to the thread each message actually lands in — a
    /// pure function of the map, so every client and every arrival order
    /// derives the same answer.
    ///
    /// Claims can nest: one conversion moves [b, c] under root a while another
    /// moves [c] under root b. A claimed root is followed through to the thread
    /// IT ended up in, so claim-rooted nesting flattens onto the outermost
    /// root. (That is what's guaranteed — NOT "threads never nest". A reply
    /// composed in a thread carries the wire flag, which is authoritative and
    /// can't be re-pointed, so if a conversion moves the message that reply's
    /// thread is rooted on, its thread ends up inside the converted one. Benign
    /// and reachable — it renders from its root's bubble in the outer thread —
    /// and only a race produces it: a "Reply in Thread" in flight while someone
    /// converts the chain it lives in.)
    ///
    /// A cycle can only come from a malformed or hostile payload (a real
    /// reply's id is always higher than the message it quotes) and resolves to
    /// no conversion at all rather than hanging. Mirrors chat.js's
    /// convertedRoots.
    nonisolated static func convertedRoots(_ claims: [Int64: ThreadConvert]) -> [Int64: Int64] {
        var out: [Int64: Int64] = [:]
        for (sid, claim) in claims {
            var cur = claim.root
            var seen: Set<Int64> = [sid]
            while let next = claims[cur], !seen.contains(cur) {
                seen.insert(cur)
                cur = next.root
            }
            if claims[cur] != nil { continue } // cycled — leave every message in it inline
            if cur > 0, cur != sid { out[sid] = cur }
        }
        return out
    }

    /// Does a conversion's claim on `m` actually hold? The sender's id list is
    /// a CLAIM, not a fact, and the receiver checks it against the message
    /// itself: a conversion moves a reply CHAIN, so each message it names must
    /// really hang off the thread it's being moved into — its own quote is
    /// either the root, or another message the conversions claimed.
    ///
    /// Without this the shipped primitive would be "move any N messages under
    /// any root", which is worse than it sounds: a conversion renders no bubble
    /// (its only trace is a transient chat-list line), the oldest claim wins
    /// forever so no later event can undo it, and deleting the convert row
    /// isn't an undo either — so one crafted payload could quietly hide a
    /// couple of hundred unrelated messages under some old root,
    /// unattributably. Now such an id is ignored and the message stays put.
    ///
    /// Order-independent, and it needs no loaded window beyond the message
    /// itself: a claimed message that hasn't arrived has no quote to check, so
    /// it stays inline until it does — the same degradation as a thread reply
    /// whose root is paged out. Mirrors chat.js's convertHolds.
    nonisolated static func convertHolds(_ m: Message, _ claims: [Int64: ThreadConvert]) -> Bool {
        guard let claim = claims[m.id] else { return false }
        let quoted = m.reply?.id ?? 0
        return quoted == claim.root || claims[quoted] != nil
    }

    /// Stamp each message with the thread a conversion moved it into. Derived,
    /// never authoritative: the claim map is the state and this is its
    /// projection onto the loaded window, re-run on every publish so a message
    /// that arrives AFTER its own conversion (an older page paging in, an
    /// out-of-order live frame) lands in the thread just the same.
    /// Mirrors chat.js's applyConverts.
    nonisolated static func applyConverts(_ list: inout [Message],
                                          _ claims: [Int64: ThreadConvert]) {
        guard !claims.isEmpty else { return }
        let roots = convertedRoots(claims)
        for i in list.indices {
            let moved = convertHolds(list[i], claims) ? roots[list[i].id] : nil
            if list[i].movedTo != moved { list[i].movedTo = moved } // 🤖 untouched rows stay untouched
        }
    }

    /// The inline reply chain hanging under `rootID` — every message that
    /// quotes it, everything that quotes those, and so on — which is exactly
    /// what "Convert to thread" moves. Empty when there's nothing to move,
    /// which is also the whole gate on offering the verb.
    ///
    /// This is the transitive quote walk the two-verb split deleted, back in
    /// the one narrow place that needs it: deciding what a conversion covers.
    /// It is NOT a membership rule — nothing reads it to decide where a message
    /// renders (that's threadRootID, still a straight read) — and it runs on
    /// the converting client only, at menu time, to build the event's id list.
    ///
    /// One forward pass suffices because `list` is in server order and a
    /// reply's id is always higher than the message it quotes. Messages already
    /// living in a thread are skipped, so the chain is only ever inline
    /// conversation — and a bubble inside a thread has no chain at all, which
    /// is what keeps the verb off the thread view's menus.
    /// Mirrors chat.js's inlineChainIds.
    nonisolated public static func inlineChainIDs(in list: [Message], root rootID: Int64) -> [Int64] {
        guard rootID > 0,
              let root = list.first(where: { $0.id == rootID }),
              threadRootID(of: root) == nil else { return [] } // unloaded, or already in a thread
        var chain: Set<Int64> = [rootID]
        var out: [Int64] = []
        for m in list {
            guard !m.pending, threadRootID(of: m) == nil,
                  let quoted = m.reply?.id, chain.contains(quoted) else { continue }
            chain.insert(m.id)
            out.append(m.id)
        }
        return out
    }

    /// The one wording for the conversion's confirm, so web, Mac and iOS ask
    /// the same question — pluralised and locale-grouped like every displayed
    /// count. It says what everyone will see and that it's one-way, because it
    /// is: v1 has no undo. Mirrors chat.js's convertConfirm.
    nonisolated public static func convertConfirm(_ n: Int) -> String {
        let what = n == 1 ? "this reply" : "these \(n.formatted(.number)) replies"
        return "Move \(what) into a thread? Everyone will see the conversation there instead of in the chat, and this can't be undone."
    }

    // Every thread reply's root (message id → root id). Mirrors chat.js's
    // threadRootOf fold — pinned by the reply_thread_grouping and
    // inline_reply_chain_is_not_a_thread vectors (test/event-vectors/chat.json).
    nonisolated static func threadRoots(_ list: [Message]) -> [Int64: Int64] {
        var roots: [Int64: Int64] = [:]
        for m in list {
            if let root = threadRootID(of: m) { roots[m.id] = root }
        }
        return roots
    }

    /// The ReplyRef a PLAIN reply to `m` carries — the exact message tapped,
    /// nothing resolved. Replying to a reply quotes that reply; the chain
    /// stacks inline in the feed and starts no thread. Mirrors chat.js's
    /// quoteTarget — pinned by reply_thread_grouping's
    /// expected_reply_targets.quote.
    nonisolated static func quoteTarget(for m: Message) -> ReplyRef {
        ReplyRef(id: m.id, name: m.name, snippet: replySnippet(m.raw))
    }

    /// Composer entry point for both platforms' startReply.
    public func quoteTarget(for m: Message) -> ReplyRef {
        Self.quoteTarget(for: m)
    }

    /// The ReplyRef a "Reply in Thread" on `m` carries — the ROOT of the
    /// thread the reply belongs in. A message already IN a thread continues
    /// that thread (its root, snapshotted fresh when loaded, the quoted
    /// snapshot until then); anything else — a plain message, a quote reply,
    /// a whole inline chain — roots a NEW thread on ITSELF, because until
    /// someone chose this verb there was no thread to join. Mirrors chat.js's
    /// threadTarget. The `thread: true` wire flag is added at the compose
    /// seam (.inThread()), never here.
    nonisolated static func threadTarget(in list: [Message], for m: Message) -> ReplyRef {
        guard let rootID = threadRootID(of: m) else { return quoteTarget(for: m) }
        if let root = list.first(where: { $0.id == rootID }) {
            return ReplyRef(id: root.id, name: root.name, snippet: replySnippet(root.raw))
        }
        // Root paged out. The frozen snapshot a FLAGGED reply carries is the
        // root's own (every thread send derives its ref from the root), so it
        // stands in. A CONVERTED message's ref is the message it quoted —
        // which is not the root — so there is nothing truthful to fall back on
        // and the id travels alone: the reply still lands in the right thread,
        // and the view says the original isn't available rather than naming
        // the wrong message.
        guard isThreadOnly(m) else { return ReplyRef(id: rootID) }
        return ReplyRef(id: rootID, name: m.reply?.name, snippet: m.reply?.snippet)
    }

    /// Composer entry point for both platforms' "Reply in Thread".
    public func threadTarget(for m: Message) -> ReplyRef {
        Self.threadTarget(in: messages, for: m)
    }

    /// What ⌘R replies to: the newest real message, yours or anyone else's
    /// (chat.js's `latest(false)`). Action lines are skipped — a /me-style
    /// line has no bubble to quote — and so are optimistic copies: their id is
    /// a synthetic pending one, so a reply staged on it would carry a sid the
    /// server has never heard of. (The web has that wart; there's no reason to
    /// port it.)
    nonisolated public static func latestReplyTarget(in list: [Message]) -> Message? {
        list.last { !$0.action && !$0.pending && $0.raw.adminLine == nil }
    }

    /// What ⌘T reacts to: the newest message that ISN'T yours (chat.js's
    /// `latest(true)`) — reacting to your own message is what the right-click
    /// menu is for. Attribution falls back to `mine`, which already resolves
    /// uid-less legacy messages by name.
    nonisolated public static func latestReactionTarget(in list: [Message]) -> Message? {
        list.last { !$0.action && !$0.pending && !$0.mine }
    }

    /// The reply thread rooted at `rootID`: the root message (when loaded)
    /// first, then every message whose thread root is that id, in server
    /// order. Membership is the flag and a direct pointer (threadRootID(of:)):
    /// an inline quote chain hanging off the same root is NOT part of the
    /// thread, it's ordinary feed conversation. When the root itself has
    /// scrolled out of the loaded window the replies still fold — the list
    /// just starts at the oldest loaded reply, under the view's note.
    /// Mirrors chat.js's
    /// threadItems — the thread view re-derives this from current state on
    /// every publish, never a cached list. Pinned by the web twin in
    /// test/apps.test.mjs and by expected_thread_items in chat.json.
    nonisolated public static func threadItems(in list: [Message], root rootID: Int64) -> [Message] {
        guard rootID > 0 else { return [] }
        var out: [Message] = []
        if let root = list.first(where: { $0.id == rootID }) { out.append(root) }
        out.append(contentsOf: list.filter { threadRootID(of: $0) == rootID })
        return out.sorted(by: feedPrecedes)
    }

    /// Feed order between two messages: confirmed ones by server id (the stable
    /// identity), with any still-pending optimistic copy LAST — never ahead of
    /// the root or of a confirmed reply. That was the cause of the thread
    /// view's "blink" when a just-sent reply sorted above the root. Native
    /// pending ids already sit above every real id (1<<62, foldOptimisticSend),
    /// so this is the explicit form of that order. Mirrors chat.js's
    /// `bySidPendingLast`, and is shared by threadItems and threadListItems so
    /// a thread's rows and the list's ordering can't fall out of step.
    nonisolated static func feedPrecedes(_ a: Message, _ b: Message) -> Bool {
        if a.pending != b.pending { return !a.pending }
        return a.id < b.id
    }

    /// One row of the Threads list: a thread as its index shows it — the line
    /// you recognise the thread by (its root's author + snippet), how many
    /// replies it holds, and whether that root is actually loaded. Equatable so
    /// SwiftUI repaints a row exactly when what it shows changed, which is what
    /// the web achieves with `threadListSignature`.
    ///
    /// Not quite the same fields, though: the web's signature is
    /// `rootSid:count:name:snippet` and omits `rootLoaded`, which IS shown —
    /// an unheaded row (a converted chain whose root paged out, so both name
    /// and snippet are empty) reads "The original message isn't available" off
    /// that flag alone. So a root paging in as a nameless, textless message
    /// changes the web's rendered line without changing its signature, and its
    /// open panel skips a repaint native would make. A corner of a corner, and
    /// a WEB-side fix (add rootLoaded to threadListSignature) — noted here
    /// rather than fixed, because this change is scoped to native.
    public struct ThreadListRow: Identifiable, Equatable, Sendable {
        /// The thread's root message id — the row's identity, and what a tap opens.
        public let rootID: Int64
        /// Is that root in the loaded window? False = the row is headed by the
        /// snapshot its replies carry, or by nothing at all (see below).
        public let rootLoaded: Bool
        public let name: String
        public let snippet: String
        /// Replies in the thread — the same number its root's tally wears.
        public let count: Int
        public var id: Int64 { rootID }

        public init(rootID: Int64, rootLoaded: Bool, name: String, snippet: String, count: Int) {
            self.rootID = rootID
            self.rootLoaded = rootLoaded
            self.name = name
            self.snippet = snippet
            self.count = count
        }
    }

    /// Every thread in the loaded window, newest activity first — what the
    /// Threads list shows. One row per thread ROOT.
    ///
    /// Membership is threadRootID(of:) — the same read the "N Replies" tally
    /// makes, so the count on a row and the count on its root can never
    /// disagree. Plain quote replies therefore never appear: an inline chain is
    /// a conversation already visible in the feed, not a thread anyone opened,
    /// and it has no thread to come back to.
    ///
    /// Ordering is by LAST REPLY, not root age: the list answers "where is the
    /// conversation", so this morning's root nobody answered sits below a
    /// week-old one someone replied to a minute ago. The last message (and the
    /// row order) is picked with the feed's own comparator, so a still-pending
    /// optimistic reply counts as the newest thing in its thread — as it
    /// visibly is.
    ///
    /// A thread whose root has scrolled out of the loaded window keeps its row,
    /// headed by the quoted snapshot its replies carry — the same fallback the
    /// thread view's own header uses (`rootLoaded` says which one a row is).
    /// Mirrors chat.js's `threadListItems`; pinned for both platforms by
    /// `expected_thread_list` in test/event-vectors/chat.json.
    nonisolated public static func threadListItems(_ list: [Message]) -> [ThreadListRow] {
        var order: [Int64] = []                // roots in first-seen order
        var counts: [Int64: Int] = [:]
        var last: [Int64: Message] = [:]       // newest message in each thread
        var stand: [Int64: ReplyRef] = [:]     // the header a rootless row wears
        for m in list {
            guard let rootID = threadRootID(of: m) else { continue }
            if counts[rootID] == nil {
                order.append(rootID)
                counts[rootID] = 0
                last[rootID] = m
                // Unloaded root: only a FLAGGED reply's ref is the root's own
                // snapshot (see threadTarget) — a CONVERTED message quotes
                // something else, so its row is headed by nothing rather than
                // by the wrong message.
                if isThreadOnly(m), let ref = m.reply { stand[rootID] = ref }
            }
            counts[rootID]! += 1
            if feedPrecedes(last[rootID]!, m) { last[rootID] = m }
        }
        // The overwhelmingly common chat has no threads at all: leave without
        // building an index of the window (this runs on every publish).
        guard !order.isEmpty else { return [] }
        var byID: [Int64: Message] = [:]
        byID.reserveCapacity(list.count)
        for m in list { byID[m.id] = m }
        let rows = order.map { rootID -> ThreadListRow in
            let root = byID[rootID]
            return ThreadListRow(rootID: rootID,
                                 rootLoaded: root != nil,
                                 name: root?.name ?? stand[rootID]?.name ?? "",
                                 snippet: root.map { replySnippet($0.raw) } ?? stand[rootID]?.snippet ?? "",
                                 count: counts[rootID] ?? 0)
        }
        // Newest activity first. Every row's `last` is a different message, so
        // the comparator is a strict total order and no two rows can tie.
        return rows.sorted { feedPrecedes(last[$1.rootID]!, last[$0.rootID]!) }
    }

    /// The ReplyRef the open thread view stages on the composer (always the
    /// thread's root) — doubling as the header stand-in while the root isn't
    /// loaded. A loaded root snapshots its name/snippet fresh; otherwise fall
    /// back to the quoted snapshot a loaded member of the thread carries (the
    /// web hands openThread the tapped message's threadTarget as this
    /// fallback; natively the tap only carries the root id, so it's re-derived
    /// from state).
    nonisolated public static func threadReplyRef(in list: [Message], root rootID: Int64) -> ReplyRef {
        if let root = list.first(where: { $0.id == rootID }) {
            return ReplyRef(id: root.id, name: root.name, snippet: replySnippet(root.raw))
        }
        if let m = list.first(where: { threadRootID(of: $0) == rootID }) {
            return threadTarget(in: list, for: m)
        }
        return ReplyRef(id: rootID)
    }

    /// Live convenience for the containers' openThread/stageThreadReply.
    public func threadReplyRef(root rootID: Int64) -> ReplyRef {
        Self.threadReplyRef(in: messages, root: rootID)
    }

    /// A reply made IN a thread (its payload's replyTo carries thread:true —
    /// ReplyRef): it belongs to the thread view, not the main feed (see
    /// mainFeedItems for the one exception). The flag is also what makes it a
    /// thread reply at all — it tallies on its root (refreshReplyCounts) and
    /// folds into threadItems where a plain quote reply does neither — and it
    /// counts as an arrival for unread/notification purposes either way.
    nonisolated public static func isThreadOnly(_ m: Message) -> Bool {
        m.reply?.thread == true
    }

    /// The main feed's item list from the full fold: every message except
    /// the thread-only replies whose ROOT is loaded (Slack's model —
    /// the feed shows a threaded root with its "N replies" tally; the replies
    /// themselves live in the thread view). ROOT-AWARE, deliberately: the
    /// tally only exists on a loaded root (refreshReplyCounts), so a thread
    /// reply whose root is older than the loaded history page would
    /// otherwise render NOWHERE — invisible on every surface until the reader
    /// blind-scrolled past the root. Such a reply degrades to an inline
    /// bubble until its root pages in, then collapses into the tally. Inline
    /// quote replies (no flag) stay in the feed as before. Order is
    /// preserved, so bubble grouping (same-sender runs) and day separators
    /// computed over THIS list treat two feed messages as neighbours even
    /// when a hidden reply sits between them in the fold. Mirrors the web's
    /// inMainFeed/viewItems; pinned by the message_in_thread,
    /// reply_thread_grouping + thread_reply_root_unloaded vectors
    /// (test/event-vectors/chat.json).
    nonisolated public static func mainFeedItems(_ list: [Message]) -> [Message] {
        let roots = threadRoots(list)
        // 🤖 No thread replies (most chats, every publish): nothing to hide, so
        // skip the id set and the filtered copy this runs on every publish.
        if roots.isEmpty { return list }
        var loaded = Set<Int64>()
        loaded.reserveCapacity(list.count)
        for m in list { loaded.insert(m.id) }
        return list.filter { m in
            // Unflagged, or flagged but pointing nowhere resolvable: a feed bubble.
            // In no thread — unflagged and unconverted, or flagged but pointing
            // nowhere resolvable: a feed bubble. (`roots` is threadRootID's
            // answer, which covers both ways in, so there's no second flag
            // check here to fall out of step with it.)
            guard let root = roots[m.id] else { return true }
            // Hidden only while its root is on screen to carry the tally.
            return !loaded.contains(root)
        }
    }

    /// A notification tap landed on this chat and every unread message is a
    /// reply living in its thread: the id to open that thread on and land
    /// upon (the newest of them), else nil.
    ///
    /// A push for a thread-only reply routes at THREAD granularity — no
    /// message id — and the feed's own unread anchor searches the VISIBLE
    /// rows, so it can't see the reply the reader was sent to: they tap the
    /// banner and find an unchanged transcript. This is the containers'
    /// answer, and it is deliberately all-or-nothing: it fires only when NO
    /// unread message is in the feed. With even one visible unread, the
    /// feed's anchor is doing the right thing (it lands on the OLDEST unread
    /// — reading continues where it left off), and auto-opening a thread
    /// would cover those unreads with a view the reader never asked for,
    /// composer armed on someone else's root.
    ///
    /// `cutoff` is the pre-tap read watermark; `feed` is mainFeedItems of the
    /// same fold. Own messages never count as unread.
    nonisolated public static func unreadThreadJump(in list: [Message], feed: [Message],
                                                    since cutoff: Int64) -> Int64? {
        let unread = list.filter { $0.at > cutoff && !$0.mine }
        guard !unread.isEmpty else { return nil }
        let visible = Set(feed.map(\.id))
        guard !unread.contains(where: { visible.contains($0.id) }) else { return nil }
        return unread.last?.id
    }

    /// Every publish's rollup: apply the conversions this chat has folded, then
    /// re-derive the thread tallies over the result. One seam for both, so no
    /// fold path (history, live frame, edit, delete, optimistic send) can
    /// publish a list that forgot a conversion. The static halves stay pure so
    /// the vector tests can drive them directly.
    @discardableResult
    private func refreshRollup(_ list: inout [Message], after change: RollupChange = .all) -> Bool {
        Self.rollup(&list, claims: converts, after: change)
    }

    // 🤖 What changed since the list was last rolled up. Only the two shapes
    // below can be proven not to move any derived field; everything else
    // (upserts, echo upgrades, conversions, batch merges, trims) is `.all`.
    enum RollupChange {
        case all
        case inserted(Int)      // one brand-new row, at this index
        case removed(Message)   // one row, as it was before removal
    }

    // 🤖 The rollup with its fast path. The full re-derivation (applyConverts
    // + refreshReplyCounts) walks the whole list and builds dictionaries over
    // it — on every live frame, so a long chat paid for its length on every
    // message. Most frames are a plain message joining the end, which can't
    // change any tally, so they skip it.
    //
    // The skip is only sound because the list BEFORE the change was already
    // rolled up: every path that publishes runs the rollup, and the paths that
    // don't (edit, reaction, markSlow) never touch id, reply, movedTo or
    // pending — the only inputs the rollup reads. So a new path that drops or
    // reorders rows (e.g. a history trim) must pass `.all`.
    //
    //   • inserted: the new row quotes nothing (no reply → no thread, no
    //     inline-chain contribution, and convertHolds can't hold), no claim
    //     names it, its own derived fields are still the defaults the full
    //     pass would give it, and no row points at its id (a reply or a
    //     conversion target arriving before its root). Then every field the
    //     full pass writes comes out identical.
    //   • removed: a row that quoted nothing and was in no thread fed no
    //     count, no firstReplyID and no inline chain, so the rows left keep
    //     theirs (replies to it keep their root and tally; they just render
    //     inline once their root is gone, which mainFeedItems decides).
    //
    // RollupIncrementalTests pins this against the full pass.
    // Returns whether the full pass ran — i.e. whether rows other than the
    // changed one may have new derived fields (the feed change log's cue).
    @discardableResult
    nonisolated static func rollup(_ list: inout [Message], claims: [Int64: ThreadConvert],
                                   after change: RollupChange) -> Bool {
        switch change {
        case .inserted(let i) where insertIsInert(list, at: i, claims: claims):
            return false
        case .removed(let m) where m.reply == nil && m.movedTo == nil:
            return false
        default:
            applyConverts(&list, claims)
            refreshReplyCounts(&list)
            return true
        }
    }

    nonisolated static func insertIsInert(_ list: [Message], at i: Int,
                                          claims: [Int64: ThreadConvert]) -> Bool {
        guard list.indices.contains(i) else { return false }
        let m = list[i]
        guard m.reply == nil, m.movedTo == nil, claims[m.id] == nil,
              m.replyCount == 0, m.firstReplyID == nil, m.threadRootID == nil,
              m.threadReplyCount == 0, !m.hasInlineChain else { return false }
        let id = m.id
        return !list.contains { $0.reply?.id == id || $0.movedTo == id }
    }

    // Re-derive each message's reply-thread tally (chat.js's replyCounts fold):
    // the "N Replies" on a root counts its THREAD — only the replies someone
    // deliberately made in it (threadRootID(of:)). An ordinary inline reply
    // contributes nothing: it's already visible right there in the feed, so a
    // tally on top of it would count the same conversation twice and read as a
    // thread nobody started. Runs once per batch, before the list publishes.
    // Static so the reply_thread_grouping vector test can drive it directly.
    nonisolated static func refreshReplyCounts(_ list: inout [Message]) {
        let roots = Self.threadRoots(list)
        var counts: [Int64: Int] = [:]
        var first: [Int64: Int64] = [:]
        // Which messages have an INLINE reply hanging off them — "Convert to
        // thread"'s gate. A direct inline reply is all it takes: the chain
        // under a message is non-empty exactly when one exists (the walk from
        // there finds at least it). Pending copies don't count — the server has
        // never heard of their ids, so no other client could resolve one.
        var answered = Set<Int64>()
        for m in list {
            if roots[m.id] == nil, !m.pending, let quoted = m.reply?.id, quoted > 0 {
                answered.insert(quoted)
            }
            guard let root = roots[m.id], root > 0 else { continue }
            counts[root, default: 0] += 1
            if first[root] == nil { first[root] = m.id }
        }
        // 🤖 Each field is written only when it differs, so a row the tally
        // didn't move stays byte-for-byte the row it was — no write into it at
        // all, rather than five same-value stores on every row of every pass.
        for i in list.indices {
            let id = list[i].id
            let root = roots[id]
            let replyCount = counts[id] ?? 0
            let firstReply = first[id]
            // A reply reads its thread's size off the same tally its root wears.
            let threadCount = root.flatMap { counts[$0] } ?? 0
            // A message already in a thread has no inline chain under it — its
            // answers are in the thread, not the transcript.
            let chain = root == nil && answered.contains(id)
            if list[i].replyCount != replyCount { list[i].replyCount = replyCount }
            if list[i].firstReplyID != firstReply { list[i].firstReplyID = firstReply }
            if list[i].threadRootID != root { list[i].threadRootID = root }
            if list[i].threadReplyCount != threadCount { list[i].threadReplyCount = threadCount }
            if list[i].hasInlineChain != chain { list[i].hasInlineChain = chain }
        }
    }

    /// The one wording for a thread's size, wherever it's shown: the root's
    /// tally, a quoted reply's thread link and the thread view's own header
    /// read as the same thing because they ARE the same string. Pluralised,
    /// and grouped for the locale (1,204 Replies). Mirrors chat.js's
    /// `replyCountLabel`.
    nonisolated public static func replyCountLabel(_ n: Int) -> String {
        n == 1 ? "1 Reply" : "\(n.formatted(.number)) Replies"
    }

    /// How many REPLIES a `threadItems` list holds — the list minus its root,
    /// when the root is loaded (it's the first item). The thread view renders
    /// root and replies as one list, so "how many rows" and "how many answers"
    /// are no longer the same number: a thread nobody has answered yet is one
    /// row and must still read "0 Replies", never "1 Reply".
    /// Mirrors chat.js's `threadReplyCount`.
    nonisolated public static func threadReplyCount(_ items: [Message], root rootID: Int64) -> Int {
        guard let first = items.first else { return 0 }
        return first.id == rootID ? items.count - 1 : items.count
    }

    /// Does this reply's quote card double as a link into its thread, and with
    /// what count? Only a THREAD reply ever wears one (an inline reply's
    /// threadReplyCount is 0 — its card quotes and jumps, nothing more), and
    /// only while its thread holds more than just it: rendered inline because
    /// its root is paged out, its card is the one way back into the
    /// conversation it belongs to. The number is the thread's WHOLE tally
    /// (the same one the root wears), never "the others besides me". Returns 0
    /// for "no thread link". Mirrors chat.js's `threadLinkCount`.
    nonisolated public static func threadLinkCount(_ m: Message) -> Int {
        m.threadReplyCount > 1 ? m.threadReplyCount : 0
    }
}
