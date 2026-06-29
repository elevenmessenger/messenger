import Foundation

// Live feed over the same /ws endpoint the web client uses. Sends and receives
// only opaque ciphertext blobs and reaction commands. Auto-reconnects, and runs
// an app-level keepalive ping (idle proxies drop WebSockets after ~60s — the
// web client does the same).

enum WSEvent {
    case connected
    case disconnected
    case message(ServerMessage)
    case reaction(id: Int64, reactions: [ReactionView])
    case typing(blob: String)
}

final class ChatSocket: NSObject {
    private let session: Session
    private var urlSession: URLSession!
    private var task: URLSessionWebSocketTask?
    private var pingTimer: Timer?
    private var closed = false

    /// Delivered on the main queue.
    var onEvent: ((WSEvent) -> Void)?

    init(session: Session) {
        self.session = session
        super.init()
        urlSession = URLSession(configuration: .default)
    }

    func connect() {
        closed = false
        var req = URLRequest(url: session.socketURL)
        // Satisfy the server's same-origin check (URLSession sends no Origin).
        req.setValue(session.origin, forHTTPHeaderField: "Origin")
        let task = urlSession.webSocketTask(with: req)
        self.task = task
        task.resume()
        emit(.connected)
        startPing()
        receive()
    }

    func close() {
        closed = true
        stopPing()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    // MARK: Sending

    func sendMessage(blob: String) {
        send(["type": "msg", "blob": blob])
    }

    func sendTyping(blob: String) {
        send(["type": "typing", "blob": blob])
    }

    func sendReaction(messageID: Int64, emoji: String, add: Bool) {
        send([
            "type": add ? "react" : "unreact",
            "message_id": messageID,
            "emoji": emoji,
        ])
    }

    private func send(_ obj: [String: Any]) {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8)
        else { return }
        task.send(.string(json)) { _ in }
    }

    // MARK: Receiving

    private func receive() {
        // receive(completionHandler:) fires on a background delegate queue. Hop to
        // main so all socket state (task, pingTimer) is only ever touched there.
        task?.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .failure:
                    self.handleDrop()
                case .success(let message):
                    if case .string(let text) = message, let data = text.data(using: .utf8) {
                        self.decode(data)
                    }
                    self.receive()
                }
            }
        }
    }

    private func decode(_ data: Data) {
        guard let type = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["type"] as? String
        else { return }
        switch type {
        case "msg":
            if let m = try? JSONDecoder().decode(ServerMessage.self, from: data) {
                emit(.message(m))
            }
        case "reaction":
            struct Frame: Decodable { let message_id: Int64; let reactions: [ReactionView]? }
            if let f = try? JSONDecoder().decode(Frame.self, from: data) {
                emit(.reaction(id: f.message_id, reactions: f.reactions ?? []))
            }
        case "typing":
            struct Frame: Decodable { let blob: String }
            if let f = try? JSONDecoder().decode(Frame.self, from: data) {
                emit(.typing(blob: f.blob))
            }
        default:
            break
        }
    }

    // MARK: Reconnect + keepalive

    private func handleDrop() {
        guard !closed else { return }
        closed = false
        stopPing()
        task = nil
        emit(.disconnected)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.closed, self.task == nil else { return }
            self.connect()
        }
    }

    private func startPing() {
        stopPing()
        let timer = Timer(timeInterval: 25, repeats: true) { [weak self] _ in
            self?.send(["type": "ping"])
        }
        RunLoop.main.add(timer, forMode: .common)
        pingTimer = timer
    }

    private func stopPing() {
        pingTimer?.invalidate()
        pingTimer = nil
    }

    private func emit(_ event: WSEvent) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
}
