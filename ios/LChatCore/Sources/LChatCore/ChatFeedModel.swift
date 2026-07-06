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
        public var edited: Bool
        public var attachmentCount: Int
        public var replyName: String?  // set when this message quotes another
    }

    @Published public private(set) var messages: [Message] = []
    @Published public private(set) var status = "loading…"

    private let instance: SavedInstance
    private let threadID: String
    private let myUserId: String
    private let api: LChatAPI?
    private let key: GroupKey?
    private var socket: ChatSocket?

    public init(instance: SavedInstance, thread: ChatThread, myUserId: String) {
        self.instance = instance
        self.threadID = thread.id
        self.myUserId = myUserId
        self.api = instance.baseURL.map { LChatAPI(baseURL: $0, token: instance.deviceToken) }
        self.key = Data(base64urlEncoded: thread.threadKeyB64).flatMap { try? GroupKey(rawKey: $0) }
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

    private func loadHistory(_ api: LChatAPI) async {
        let rows = await api.messages(thread: threadID, after: 0)
        for row in rows { fold(id: row.id, at: row.created_at, blob: row.blob) }
        status = "\(messages.count) messages"
    }

    private func apply(_ frame: ChatSocket.Frame) {
        guard frame.thread_id == threadID else { return }
        switch frame.type {
        case "msg":
            // Ephemeral frames are relay-only presence (typing) — never rendered.
            guard frame.ephemeral != true, let id = frame.id, let blob = frame.blob else { return }
            fold(id: id, at: frame.created_at ?? 0, blob: blob)
        case "edit":
            guard let id = frame.id, let blob = frame.blob, let key,
                  let p = try? key.decryptJSON(MessagePayload.self, blob: blob),
                  let i = messages.firstIndex(where: { $0.id == id }) else { return }
            messages[i].text = p.text ?? ""
            messages[i].edited = true
        case "delete":
            guard let id = frame.id else { return }
            messages.removeAll { $0.id == id }
        default:
            break // react/unreact/typing — later message types
        }
    }

    // Decrypt one stored blob into the list (upsert by id — history refetch and
    // the live echo of an already-seen message must not duplicate).
    private func fold(id: Int64, at: Int64, blob: String) {
        guard let key, let p = try? key.decryptJSON(MessagePayload.self, blob: blob),
              p.isRenderableChat else { return }
        var text = p.text ?? ""
        if text.isEmpty, let n = p.attachments?.count, n > 0 {
            text = n == 1 ? "📎 attachment" : "📎 \(n) attachments"
        }
        // Own-message check mirrors the web (ownMessage in ui.js): uid when the
        // payload carries one, else the screen name (old payloads).
        let mine = p.uid.map { !myUserId.isEmpty && $0 == myUserId }
            ?? (p.name == instance.screenName)
        let msg = Message(id: id, name: p.name ?? "", text: text, mine: mine, at: at,
                          edited: false, attachmentCount: p.attachments?.count ?? 0,
                          replyName: p.replyTo?.name)
        if let i = messages.firstIndex(where: { $0.id == id }) {
            messages[i] = msg
        } else {
            messages.append(msg)
            messages.sort { $0.id < $1.id }
        }
    }
}
