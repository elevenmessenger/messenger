import Foundation
import SwiftUI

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
        public let id: Int64      // server message id — the stable identity
        public var name: String
        public var text: String
        public var mine: Bool
        public var at: Int64      // server created_at, seconds
        public var action: Bool = false // /me-style line, centred, no bubble
        public var edited: Bool
        public var attachments: [Attachment] = []
        public var reply: ReplyRef?    // set when this message quotes another
        public var reactions: [Reaction] = []
        // Folded from the other direction: how many messages quote THIS one,
        // and where the thread of replies starts (the web's "N Replies" tag).
        public var replyCount: Int = 0
        public var firstReplyID: Int64?
    }

    @Published public private(set) var messages: [Message] = []
    @Published public private(set) var status = "loading…"

    private let instance: SavedInstance
    private let threadID: String
    private let threadKeyB64: String
    private let myUserId: String
    private let api: LChatAPI?
    private let key: GroupKey?
    private var socket: ChatSocket?

    public init(instance: SavedInstance, thread: ChatThread, myUserId: String) {
        self.instance = instance
        self.threadID = thread.id
        self.threadKeyB64 = thread.threadKeyB64
        self.myUserId = myUserId
        self.api = instance.baseURL.map { LChatAPI(baseURL: $0, token: instance.deviceToken) }
        self.key = Data(base64urlEncoded: thread.threadKeyB64).flatMap { try? GroupKey(rawKey: $0) }
    }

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
        guard let plain = data.flatMap({ try? key.decryptBytes($0) }) else { return nil }
        BlobDataCache.shared.put(att.id, plain)
        return plain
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
        private var buffer = Data()
        private var expected: Int64 = 0
        private var ok = false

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
        guard let api, key != nil, let base = instance.baseURL else {
            status = "no usable key for this chat"
            return
        }
        Task { await loadHistory(api) }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { [weak self] frame in self?.apply(frame) }
        socket?.onStatus = { [weak self] s in
            guard let self else { return }
            self.status = s
            // A reconnect may have missed frames; re-pull history (upsert by id,
            // so this is idempotent) to converge.
            if s == "connected", !self.messages.isEmpty { Task { await self.loadHistory(api) } }
        }
        self.socket = socket
        socket?.start()
    }

    public func stop() { socket?.stop() }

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
    }

    private struct OutFrame: Encodable {
        let type = "msg"
        let thread_id: String
        let blob: String
    }

    /// Encrypt and send a message — the first native write path. Returns false
    /// (and sends nothing) when the socket is down or encryption is impossible,
    /// so the composer keeps the typed text to resend, like the web's.
    public func send(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let key, let socket else { return false }
        var payload = Outgoing(text: trimmed, name: instance.screenName,
                               ts: Int64(Date().timeIntervalSince1970 * 1000))
        if !myUserId.isEmpty { payload.uid = myUserId }
        guard let blob = try? key.encryptJSON(payload),
              let frame = try? JSONEncoder().encode(OutFrame(thread_id: threadID, blob: blob)),
              let json = String(data: frame, encoding: .utf8) else { return false }
        // The hub stores + broadcasts to everyone including us; the echo frame
        // folds the message into the list (same as the web — no optimistic row).
        return socket.send(json)
    }

    private func loadHistory(_ api: LChatAPI) async {
        let rows = await api.messages(thread: threadID, after: 0)
        for row in rows {
            fold(id: row.id, at: row.created_at, blob: row.blob,
                 edited: (row.edited_at ?? 0) > 0, reactions: row.reactions ?? [])
        }
        status = "\(messages.count) messages"
    }

    private func apply(_ frame: ChatSocket.Frame) {
        guard frame.thread_id == threadID else { return }
        switch frame.type {
        case "msg":
            // Ephemeral frames are relay-only presence (typing) — never rendered.
            guard frame.ephemeral != true, let id = frame.id, let blob = frame.blob else { return }
            fold(id: id, at: frame.created_at ?? 0, blob: blob)
        case "reaction":
            // The hub rebroadcasts the FULL per-emoji tally after every toggle.
            // The broadcast can't carry `mine` (one frame fans out to the whole
            // thread), so keep our own flag for any emoji that survives — only
            // wrong in the rare case of un-reacting from another device, and
            // self-heals on the next history load.
            guard let id = frame.message_id,
                  let i = messages.firstIndex(where: { $0.id == id }) else { return }
            let previous = messages[i].reactions
            messages[i].reactions = (frame.reactions ?? []).map { r in
                var r = r
                if r.mine == nil { r.mine = previous.first { $0.emoji == r.emoji }?.mine }
                return r
            }
        case "edit":
            guard let id = frame.id, let blob = frame.blob, let key,
                  let p = try? key.decryptJSON(MessagePayload.self, blob: blob),
                  let i = messages.firstIndex(where: { $0.id == id }) else { return }
            messages[i].text = p.text ?? ""
            messages[i].edited = true
        case "delete":
            guard let id = frame.id else { return }
            messages.removeAll { $0.id == id }
            refreshReplyCounts()
        default:
            break // react/unreact/typing — later message types
        }
    }

    // Decrypt one stored blob into the list (upsert by id — history refetch and
    // the live echo of an already-seen message must not duplicate).
    private func fold(id: Int64, at: Int64, blob: String,
                      edited: Bool = false, reactions: [Reaction] = []) {
        guard let key, let p = try? key.decryptJSON(MessagePayload.self, blob: blob),
              p.isRenderableChat else { return }
        let attachments = p.attachments ?? []
        let text = p.text ?? ""
        // Own-message check mirrors the web (ownMessage in ui.js): uid when the
        // payload carries one, else the screen name (old payloads).
        let mine = p.uid.map { !myUserId.isEmpty && $0 == myUserId }
            ?? (p.name == instance.screenName)
        var msg = Message(id: id, name: p.name ?? "", text: text, mine: mine, at: at,
                          action: p.action ?? false, edited: edited,
                          attachments: attachments, reply: p.replyTo, reactions: reactions)
        if let i = messages.firstIndex(where: { $0.id == id }) {
            // A live echo carries no reactions/edit state — keep what we have
            // unless the refold supplies fresher values.
            if msg.reactions.isEmpty { msg.reactions = messages[i].reactions }
            if !msg.edited { msg.edited = messages[i].edited }
            messages[i] = msg
        } else {
            messages.append(msg)
            messages.sort { $0.id < $1.id }
        }
        refreshReplyCounts()
    }

    // Re-derive each message's reply tally (chat.js's replyCounts fold): a
    // quote names its parent, so count inbound quotes per id. Runs after any
    // list mutation; the list is one page of history, so O(n) is nothing.
    private func refreshReplyCounts() {
        var counts: [Int64: Int] = [:]
        var first: [Int64: Int64] = [:]
        for m in messages {
            guard let parent = m.reply?.id, parent > 0 else { continue }
            counts[parent, default: 0] += 1
            if first[parent] == nil { first[parent] = m.id }
        }
        for i in messages.indices {
            messages[i].replyCount = counts[messages[i].id] ?? 0
            messages[i].firstReplyID = first[messages[i].id]
        }
    }
}
