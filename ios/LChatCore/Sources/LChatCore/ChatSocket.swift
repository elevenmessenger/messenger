import Foundation

// The live half of the transport: a WebSocket to /ws?token=…, receiving the
// hub's fan-out frames (hub.go wsOut and friends) and sending "msg" frames
// back. Everything on the wire is ciphertext blobs + routing metadata —
// encryption/decryption happens in whoever uses the socket (ChatFeedModel),
// never here.
public final class ChatSocket: NSObject, URLSessionWebSocketDelegate {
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

    private let url: URL
    private let origin: String
    private var task: URLSessionWebSocketTask?
    private var pingTimer: Timer?
    // Own session, so the delegate's didOpen callback can report "connected"
    // when the handshake actually completes (resume() alone proves nothing).
    // The session retains its delegate — stop() invalidates it to break the
    // cycle, and start() mints a fresh one.
    private var session: URLSession?
    // Bumped on every start()/stop(); callbacks from a previous generation's
    // task (its error, its reconnect timer) see a stale value and stand down.
    private var generation = 0
    // The connect→handshake signpost, open between connect() and didOpen.
    // Main-thread state, like everything else here — the delegate queue is
    // background (frame decode), so delegate callbacks hop to main first.
    private var connectSpan: Perf.Span?

    // baseURL is the instance origin (https://host[:port]); the socket rides
    // ws(s)://host/ws?token=…. The Origin header must be set explicitly — the
    // hub's Accept applies the browser same-origin check, and a native client
    // sends no Origin by default.
    public init?(baseURL: URL, token: String) {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        comps.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { return nil }
        self.url = url
        var o = "\(baseURL.scheme ?? "https")://\(baseURL.host ?? "")"
        if let port = baseURL.port { o += ":\(port)" }
        self.origin = o
        super.init()
    }

    public func start() {
        generation += 1
        connect(gen: generation)
    }

    public func stop() {
        generation += 1
        connectSpan?.end(record: false) // mid-handshake stop isn't a slow connect
        connectSpan = nil
        pingTimer?.invalidate()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel() // breaks the session→delegate retain
        session = nil
    }

    /// Whether a live task is up — the send paths check this synchronously
    /// (keep-the-typed-text-on-a-down-socket), then encrypt + send off main.
    public var isLive: Bool { task?.state == .running }

    /// Send one already-encoded JSON frame. Returns false when the socket has
    /// no live task — the caller keeps what it was sending (the web's emit
    /// resolves false on a down socket for the same reason: never silently
    /// drop what was typed). Thread-safe: the underlying WebSocket task
    /// accepts sends from any thread, so the off-main crypto lane calls this
    /// directly.
    @discardableResult
    public func send(_ jsonText: String) -> Bool {
        guard let task, task.state == .running else { return false }
        task.send(.string(jsonText)) { _ in }
        return true
    }

    deinit { stop() }

    // "connected" arrives via the delegate when the handshake actually
    // completes — resuming the task only means we've started trying. The
    // delegate queue is a background queue now, so hop to main before touching
    // main-owned state (`task`, the span) or the consumer's callback.
    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didOpenWithProtocol protocol: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, webSocketTask === self.task else { return }
            self.connectSpan?.end()
            self.connectSpan = nil
            self.onStatus?("connected")
        }
    }

    // Frames land (and their JSON decodes) here, off main — every socket on the
    // instance receives EVERY thread's frames, so a busy group otherwise decodes
    // the same burst on the main thread once per open/parked model (#465).
    private let receiveQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "chat-socket-receive"
        return q
    }()

    private func connect(gen: Int) {
        guard gen == generation else { return }
        // A dangling span from a failed attempt closes unrecorded — only a
        // completed handshake is an honest connect duration.
        connectSpan?.end(record: false)
        connectSpan = Perf.begin("socket.connect", slowMs: 3000)
        var req = URLRequest(url: url)
        req.setValue(origin, forHTTPHeaderField: "Origin")
        if session == nil {
            session = URLSession(configuration: .default, delegate: self, delegateQueue: receiveQueue)
        }
        let task = session!.webSocketTask(with: req)
        self.task = task
        task.resume()
        receive(task, gen: gen)

        // Protocol-level pings keep NATs/proxies from reaping an idle socket
        // (the server's websocket library answers them without surfacing a frame).
        // While the app is frontmost, ride the same beat with an "active" frame —
        // presence + push suppression (see appIsActive above).
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            self?.task?.sendPing { _ in }
            // No beat needed on connect itself — the server counts connecting
            // as activity (hub.go handleWS).
            if Self.appIsActive() { self?.send(#"{"type":"active"}"#) }
        }
    }

    private func receive(_ task: URLSessionWebSocketTask, gen: Int) {
        task.receive { [weak self] result in
            // Decode on the delegate queue (background, serial — order kept);
            // only the generation check + delivery hop to main.
            var frame: Frame?
            if case .success(.string(let text)) = result {
                frame = try? JSONDecoder().decode(Frame.self, from: Data(text.utf8))
                frame?.raw = text
            }
            let failed: Bool
            if case .failure = result { failed = true } else { failed = false }
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                if failed {
                    // Dropped (sleep, network blip, server restart) — reconnect and
                    // let the consumer refetch what it missed.
                    Perf.event("socket.reconnect")
                    self.onStatus?("reconnecting…")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        self?.connect(gen: gen)
                    }
                    return
                }
                if let frame { self.onFrame?(frame) }
                self.receive(task, gen: gen)
            }
        }
    }
}
