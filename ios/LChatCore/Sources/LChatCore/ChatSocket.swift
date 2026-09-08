import Foundation
import MobileCore

// The live half of the transport: a WebSocket to /ws?token=…, receiving the
// hub's fan-out frames (hub.go wsOut and friends) and sending "msg" frames
// back. Everything on the wire is ciphertext blobs + routing metadata —
// encryption/decryption happens in whoever uses the socket (ChatFeedModel),
// never here.
public final class ChatSocket: NSObject {
    // One hub frame, decoded leniently: the hub sends several shapes (msg /
    // edit / delete / typing) that share `type` + `thread_id`; fields
    // the shape doesn't carry just stay nil. Reactions are now encrypted events
    // (type="reaction") inside "msg" frames. dm_closed / dm_reopened (#578)
    // carry only type + thread_id and need no fields of their own.
    public struct Frame: Decodable {
        public let type: String
        public let thread_id: String?
        public let id: Int64?          // message id (msg/edit; the deleted id for delete)
        public let created_at: Int64?  // seconds
        public let blob: String?
        public let edited_at: Int64?
        public let ephemeral: Bool?    // relay-only traffic (presence) — never stored
        public let user_id: String?    // "presence" / "label" frames: whose state changed
        public let presence: String?   // "presence" frames: "online" | "away" | "offline"
        public let last_read_at: Int64?    // "read" frames: our watermark, moved on another device
        public let kind: String?       // "apps_changed" frames: "created" | "updated" | "removed"
        // The wire text this frame decoded from, attached after decode (never
        // a server field — CodingKeys excludes it): debug surfaces show what
        // actually arrived, fields the lenient decode ignores included.
        public var raw: String? = nil

        private enum CodingKeys: String, CodingKey {
            case type, thread_id, id, created_at, blob, edited_at, ephemeral,
                 user_id, presence, last_read_at, kind
        }
    }

    /// Delivered on the main thread.
    public var onFrame: ((Frame) -> Void)?
    /// Connection state changes ("connected" / "reconnecting…"), main thread.
    public var onStatus: ((String) -> Void)?

    /// Whether the app is frontmost — set once per platform at startup (iOS:
    /// applicationState, Mac: NSApp.isActive). While true, every open socket
    /// heartbeats an "active" frame (the same beat the web sends every 30s
    /// while visible): the server uses it to suppress push to a person who's
    /// reading, and to resolve online-vs-idle presence (presence.go). Read on
    /// the main thread (the ping timer's), like everything else here.
    public static var appIsActive: () -> Bool = { true }

    private let transport: CoreTransport
    private var listener: SocketListener?
    private var generation = 0
    private var pingTimer: Timer?
    private let sendQueue = DispatchQueue(label: "chat-socket-send")

    public init?(baseURL: URL, token: String) {
        guard let transport = CoreTransport(baseURL.absoluteString, token: token) else { return nil }
        self.transport = transport
        super.init()
    }

    public func start() {
        stop()
        let gen = generation
        let sink = SocketListener { [weak self] text in
            guard let data = text.data(using: .utf8),
                  var frame = try? JSONDecoder().decode(Frame.self, from: data) else { return }
            frame.raw = text
            let delivered = frame
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.generation else { return }
                switch delivered.type {
                case "ready": self.onStatus?("connected")
                case "disconnected": self.onStatus?("reconnecting…")
                default: self.onFrame?(delivered)
                }
            }
        }
        listener = sink
        transport.start(sink)
        pingTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            if Self.appIsActive() { self?.send(#"{"type":"active"}"#) }
        }
    }

    public func stop() {
        generation += 1
        pingTimer?.invalidate()
        pingTimer = nil
        transport.stop()
        listener = nil
    }

    public var isLive: Bool { transport.connected() }

    /// Queue a write without blocking UI/crypto callers. Server echoes remain
    /// authoritative, exactly as in the previous URLSession adapter.
    @discardableResult
    public func send(_ jsonText: String) -> Bool {
        guard transport.connected() else { return false }
        let transport = transport
        sendQueue.async { try? transport.send(jsonText) }
        return true
    }

    deinit { transport.stop() }
}

private final class SocketListener: NSObject, CoreListenerProtocol {
    private let receive: (String) -> Void
    init(_ receive: @escaping (String) -> Void) { self.receive = receive }
    func onEvent(_ event: String?) { if let event { receive(event) } }
}
