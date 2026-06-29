import Foundation
import UIKit
import UserNotifications

// Typing-indicator cadence, mirroring chat.js: re-broadcast every interval while
// typing; tell receivers to keep showing it for the (longer) expiry so a single
// late beat doesn't make it flicker.
private let kTypingInterval: TimeInterval = 10
private let kTypingExpiry = 15

// One decrypted, ready-to-render message.
struct ChatMessage: Identifiable {
    let id: Int64
    let createdAt: Int64
    var payload: MessagePayload
    var reactions: [ReactionView]
    let mine: Bool

    var date: Date {
        if let ts = payload.ts { return Date(timeIntervalSince1970: ts / 1000) }
        return Date(timeIntervalSince1970: TimeInterval(createdAt))
    }
}

@MainActor
final class ChatStore: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var connected = true
    @Published private(set) var groupName = "lchat"
    @Published private(set) var loadError: String?
    @Published private(set) var unread = 0

    // Who's currently typing (drives the subtle indicator above the composer).
    @Published private(set) var typingNames: [String] = []

    // Whether the app is frontmost. New messages that land while it isn't count
    // toward the app-icon badge (works best on Mac, which keeps the socket alive
    // in the background; iOS suspends it without push).
    private var appActive = true

    private(set) var session: Session
    private let api: LChatAPI
    private var key: GroupKey?
    private var socket: ChatSocket?

    private var seen = Set<Int64>()
    private var lastId: Int64 = 0
    private var myReactions: [Int64: Set<String>] = [:]   // emojis this device applied
    private var replyCounts: [Int64: Int] = [:]
    private var imageCache: [String: UIImage] = [:]

    // Typing indicators. Received: sender name -> when their hint lapses, swept
    // every second while anyone's active. Sent: a beat re-broadcasts while you
    // type, an idle timer stops it once you pause (peers then expire it).
    private var typingUntil: [String: Date] = [:]
    private var typingSweep: Timer?
    private var typingBeat: Timer?
    private var typingIdle: Timer?

    init(session: Session) {
        self.session = session
        self.api = LChatAPI(baseURL: session.baseURL, token: session.token)
        self.key = try? GroupKey(base64url: session.keyB64)
        if key == nil { loadError = "This link's secret key is malformed." }
    }

    // MARK: Lifecycle

    func start() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.badge])
        groupName = await api.groupName()
        await loadHistory()
        let socket = ChatSocket(session: session)
        socket.onEvent = { [weak self] event in self?.handle(event) }
        self.socket = socket
        socket.connect()
    }

    /// Track foreground state. Becoming active clears the unread badge.
    func setAppActive(_ active: Bool) {
        appActive = active
        if active {
            unread = 0
            updateBadge(0)
        }
    }

    private func updateBadge(_ n: Int) {
        UNUserNotificationCenter.current().setBadgeCount(n)
    }

    /// Highest message id seen so far (drives the chat list's unread badge).
    var latestId: Int64 { lastId }

    /// Stop the live connection (leaving the chat or removing it). Persistence of
    /// the chat list itself lives in AppState.
    func disconnect() {
        stopTyping()
        typingSweep?.invalidate(); typingSweep = nil
        socket?.close()
    }

    func rename(_ name: String) {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        guard !trimmed.isEmpty, trimmed != session.name else { return }
        session.name = trimmed
    }

    private func loadHistory() async {
        guard key != nil else { return }
        do {
            let msgs = try await api.messages(after: 0)
            for m in msgs { ingest(m) }
        } catch {
            loadError = "Couldn't load messages. Pull to retry."
        }
    }

    // MARK: Socket events

    private func handle(_ event: WSEvent) {
        switch event {
        case .connected:
            connected = true
            Task { await fillGap() }
        case .disconnected:
            connected = false
        case .message(let m):
            ingest(m, live: true)
        case .reaction(let id, let reactions):
            applyReactions(id: id, reactions: reactions)
        case .typing(let blob):
            handleTyping(blob: blob)
        }
    }

    private func fillGap() async {
        guard let missed = try? await api.messages(after: lastId) else { return }
        for m in missed { ingest(m, live: true) }
    }

    // MARK: Ingest

    private func ingest(_ m: ServerMessage, live: Bool = false) {
        guard let key, !seen.contains(m.id) else { return }
        seen.insert(m.id)
        lastId = max(lastId, m.id)
        // Skip messages we can't decrypt or whose kind this client doesn't
        // render (a nil type is a legacy chat). They stay in `seen`/lastId so
        // gap fill won't re-fetch them — chat.js advances both before decrypt.
        guard let payload = try? key.decryptJSON(MessagePayload.self, blob: m.blob),
              MessageType.accepts(payload.type) else { return }

        var mine = Set<String>()
        if let rs = m.reactions {
            mine = Set(rs.filter { $0.mine == true }.map(\.emoji))
            if !mine.isEmpty { myReactions[m.id] = mine }
        }
        if let parent = payload.replyTo?.id {
            replyCounts[parent, default: 0] += 1
        }
        let msg = ChatMessage(
            id: m.id,
            createdAt: m.created_at,
            payload: payload,
            reactions: m.reactions ?? [],
            mine: payload.name == session.name
        )
        insertSorted(msg)

        // A message that arrives while we're backgrounded bumps the app-icon badge.
        if live, !appActive, !msg.mine {
            unread += 1
            updateBadge(unread)
        }
    }

    private func insertSorted(_ msg: ChatMessage) {
        if let idx = messages.firstIndex(where: { $0.id > msg.id }) {
            messages.insert(msg, at: idx)
        } else {
            messages.append(msg)
        }
    }

    func replyCount(for id: Int64) -> Int { replyCounts[id] ?? 0 }

    // MARK: Reactions

    /// Server broadcast: authoritative counts, but no per-device "mine" flag —
    /// recompute that from what this device has applied (same as chat.js).
    private func applyReactions(id: Int64, reactions: [ReactionView]) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        let mine = myReactions[id] ?? []
        messages[idx].reactions = reactions.map {
            ReactionView(emoji: $0.emoji, count: $0.count, mine: mine.contains($0.emoji))
        }
    }

    func isMine(_ id: Int64, _ emoji: String) -> Bool {
        myReactions[id]?.contains(emoji) ?? false
    }

    func toggleReaction(_ id: Int64, _ emoji: String) {
        // Bail before touching local state if we can't actually send — an offline
        // toggle would never reach the server and would drift permanently (the web
        // client guards the same way).
        guard connected, let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        var mine = myReactions[id] ?? []
        let adding = !mine.contains(emoji)
        var list = messages[idx].reactions

        if adding {
            mine.insert(emoji)
            if let i = list.firstIndex(where: { $0.emoji == emoji }) {
                list[i] = ReactionView(emoji: emoji, count: list[i].count + 1, mine: true)
            } else {
                list.append(ReactionView(emoji: emoji, count: 1, mine: true))
            }
        } else {
            mine.remove(emoji)
            if let i = list.firstIndex(where: { $0.emoji == emoji }) {
                let c = list[i].count - 1
                if c <= 0 { list.remove(at: i) }
                else { list[i] = ReactionView(emoji: emoji, count: c, mine: false) }
            }
        }
        myReactions[id] = mine
        messages[idx].reactions = list
        socket?.sendReaction(messageID: id, emoji: emoji, add: adding)
    }

    // MARK: Typing indicator

    /// The composer changed: beat a typing hint while there's text, stop on empty.
    func composerChanged(isEmpty: Bool) {
        if isEmpty { stopTyping(); return }
        if typingBeat == nil {
            sendTyping()
            typingBeat = scheduled(every: kTypingInterval, repeats: true) { [weak self] in
                self?.sendTyping()
            }
        }
        // Restart the idle timer: one quiet interval and we stop beating.
        typingIdle?.invalidate()
        typingIdle = scheduled(every: kTypingInterval, repeats: false) { [weak self] in
            self?.stopTyping()
        }
    }

    private func sendTyping() {
        guard let key, connected else { return }
        let payload = TypingPayload(name: session.name, expiry: kTypingExpiry)
        guard let blob = try? key.encryptJSON(payload) else { return }
        socket?.sendTyping(blob: blob)
    }

    private func stopTyping() {
        typingBeat?.invalidate(); typingBeat = nil
        typingIdle?.invalidate(); typingIdle = nil
    }

    /// A received typing hint: ignore our own echo, then (re)set that sender's
    /// expiry to now + their requested duration and start the sweep.
    private func handleTyping(blob: String) {
        guard let key, let p = try? key.decryptJSON(TypingPayload.self, blob: blob) else { return }
        guard p.name != session.name else { return }
        let secs = min(max(p.expiry, 0), 60) // clamp; a hostile peer can't pin it forever
        guard secs > 0 else { return }
        typingUntil[p.name] = Date().addingTimeInterval(TimeInterval(secs))
        refreshTyping()
        if typingSweep == nil {
            typingSweep = scheduled(every: 1, repeats: true) { [weak self] in self?.sweepTyping() }
        }
    }

    private func sweepTyping() {
        refreshTyping()
        if typingUntil.isEmpty { typingSweep?.invalidate(); typingSweep = nil }
    }

    /// Drop lapsed senders and republish the (sorted, stable) name list.
    private func refreshTyping() {
        let now = Date()
        typingUntil = typingUntil.filter { $0.value > now }
        typingNames = typingUntil.keys.sorted()
    }

    // A main-runloop timer whose body runs back on the main actor. Mirrors the
    // keepalive timer in ChatSocket; the @MainActor hop keeps store state on one
    // thread.
    private func scheduled(every seconds: TimeInterval, repeats: Bool, _ body: @escaping () -> Void) -> Timer {
        let t = Timer(timeInterval: seconds, repeats: repeats) { _ in
            Task { @MainActor in body() }
        }
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    // MARK: Sending

    func send(text: String, attachment: Attachment?, replyTo: ReplyTo?) {
        guard let key else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || attachment != nil else { return }
        stopTyping() // sending means you've stopped typing this message
        var payload = MessagePayload(name: session.name)
        payload.type = MessageType.chat
        payload.text = trimmed
        payload.ts = (Date().timeIntervalSince1970 * 1000).rounded()
        if let attachment { payload.attachments = [attachment] }
        if let replyTo { payload.replyTo = replyTo }
        guard let blob = try? key.encryptJSON(payload) else { return }
        socket?.sendMessage(blob: blob)
    }

    /// Encrypt + upload a file, returning its attachment metadata. Images are
    /// downscaled/re-encoded first; any other file uploads as-is.
    func uploadAttachment(_ data: Data, fileName: String, fileType: String?) async -> Attachment? {
        guard let key else { return nil }
        let processed = processImageForUpload(data, fileType: fileType)
        let bytes = processed?.data ?? data
        let type = processed?.type ?? fileType ?? "application/octet-stream"
        guard let enc = try? key.encryptBytes(bytes), let id = try? await api.upload(enc) else {
            return nil
        }
        var att = Attachment(id: id, name: fileName, type: type, size: bytes.count)
        att.w = processed?.w
        att.h = processed?.h
        return att
    }

    // MARK: Attachment download/decrypt

    func loadImage(_ att: Attachment) async -> UIImage? {
        if let cached = imageCache[att.id] { return cached }
        guard let data = await decryptedBytes(att) else { return nil }
        guard let img = UIImage(data: data) else { return nil }
        imageCache[att.id] = img
        return img
    }

    func decryptedBytes(_ att: Attachment) async -> Data? {
        guard let key, let blob = try? await api.blob(id: att.id) else { return nil }
        return try? key.decryptBytes(blob)
    }
}
