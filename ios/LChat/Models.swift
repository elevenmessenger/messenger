import Foundation

// The persisted identity for one chat on this device. The key never leaves the
// device and is stored in the Keychain (see Keychain.swift), mirroring the
// "the key is load-bearing" rule from CLAUDE.md.
struct Session: Codable, Equatable {
    var baseURL: URL   // e.g. https://chat.example.com — derived from the invite link
    var token: String  // invite token (transport auth only; NOT a decryption key)
    var keyB64: String // base64url AES-GCM key from the link's #fragment
    var name: String   // screen name

    /// wss/ws URL for the live feed, matching baseURL's scheme.
    var socketURL: URL {
        var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        c.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        c.path = "/ws"
        c.queryItems = [URLQueryItem(name: "token", value: token)]
        return c.url!
    }

    /// The Origin header value to present on the WebSocket upgrade, so the
    /// server's same-origin check is satisfied.
    var origin: String {
        var s = baseURL.scheme.map { "\($0)://" } ?? ""
        s += baseURL.host ?? ""
        if let port = baseURL.port { s += ":\(port)" }
        return s
    }
}

// A saved chat: the invite URL (which carries host, token and key in its
// #fragment for legacy links) plus the screen name — persisted between runs.
// lastSeenId drives the unread count shown in the chat list.
//
// New-format (server-blind) invite links don't carry the key — it's fetched and
// unwrapped by the web join flow inside the WKWebView, which then hands the
// resolved session back to us. We persist that as claimedToken/claimedKey so
// later opens skip the join screen and the native title can fetch the group name.
struct SavedChat: Codable, Identifiable, Equatable {
    var url: String
    var name: String
    var lastSeenId: Int64 = 0
    // Filled in once a new-format invite has been claimed via the webview. nil for
    // legacy links (whose token/key come straight from the URL).
    var claimedToken: String?
    var claimedKey: String?

    var id: String { url }

    /// The origin (scheme://host[:port]) of the stored link.
    var origin: URL? {
        guard let c = URLComponents(string: url), let scheme = c.scheme, let host = c.host else { return nil }
        var o = URLComponents()
        o.scheme = scheme
        o.host = host
        o.port = c.port
        return o.url
    }

    /// A usable Session, or nil if we don't have the key yet. Prefers a resolved
    /// (claimed) new-format session; otherwise parses a legacy `#k=` link.
    var session: Session? {
        if let token = claimedToken, let key = claimedKey, let base = origin {
            return Session(baseURL: base, token: token, keyB64: key, name: name)
        }
        guard let p = LChatAPI.parseInvite(url) else { return nil }
        return Session(baseURL: p.baseURL, token: p.token, keyB64: p.keyB64, name: name)
    }

    /// The URL the WKWebView should load: the chat origin (`/`) once we have a
    /// session to seed, otherwise the raw `/join/…` link so the web claims it.
    var loadURL: URL? { session?.baseURL ?? URL(string: url) }

    /// The token used to de-duplicate chats (claimed device token, else the legacy
    /// invite token from the URL).
    var token: String? { claimedToken ?? LChatAPI.parseInvite(url)?.token }
}

// What /api/messages and the "msg" WebSocket frame return. Opaque to the server.
struct ServerMessage: Codable, Identifiable {
    let id: Int64
    let created_at: Int64
    let blob: String
    var reactions: [ReactionView]?
}

struct ReactionView: Codable, Hashable {
    let emoji: String
    let count: Int
    var mine: Bool?
}

// The decrypted message body — same shape chat.js builds before encrypt().
struct MessagePayload: Codable {
    var name: String
    var text: String?
    var ts: Double?              // ms since epoch (Date.now() on the web)
    var attachments: [Attachment]?
    var replyTo: ReplyTo?
    var type: String?            // message kind; see MessageType (nil == legacy chat)
}

// Message-content typing — mirrors web/static/message.js. The `type` rides
// inside the encrypted payload (the server only ever sees ciphertext), so it's
// an end-to-end signal between clients, never server metadata. Everything is a
// "chat" message today; tagging them now lets future clients add other payload
// kinds and lets each client decide which kinds it will render.
enum MessageType {
    // The type this client stamps on every message it sends.
    static let chat = "chat"

    // A transient "is typing" presence hint. It rides its own WebSocket frame
    // (never stored, never pushed) and is handled before the feed, so it stays
    // out of `accepted` below — it must never render as a message.
    static let typing = "typing"

    // The types this client will render. A nil/absent type is a legacy message
    // from before payloads were tagged, so it's treated as a chat. Narrowing
    // this set — or dropping the nil allowance — is how we get "more limited".
    private static let accepted: Set<String> = [chat]

    // Whether a decrypted payload of the given type should be rendered.
    static func accepts(_ type: String?) -> Bool {
        guard let type else { return true }
        return accepted.contains(type)
    }
}

// A typing indicator's decrypted body — the sender's name and how long (seconds)
// receivers should keep showing it. Encoded keys match web/static/chat.js exactly
// (`type`/`name`/`expiry`) so the blob crosses platforms. `expiry` is integer
// seconds; keep it Int so a peer's `15` decodes cleanly.
struct TypingPayload: Codable {
    var type: String = MessageType.typing
    var name: String
    var expiry: Int
}

struct Attachment: Codable, Hashable {
    var id: String
    var name: String?
    var type: String?
    var size: Int?
    var w: Int?
    var h: Int?

    var isImage: Bool { type?.hasPrefix("image/") ?? false }
}

struct ReplyTo: Codable, Hashable {
    var id: Int64
    var name: String?
    var snippet: String?
}

// Invite lookup result (/api/invite/{token}).
struct InviteInfo: Codable {
    let ok: Bool
    var revoked: Bool?
    var label: String?
}

// The fixed reaction set. Copied verbatim from hub.go's allowedReactions —
// `❤️` carries a U+FE0F variation selector; a server reaction that doesn't match
// exactly is silently dropped.
let kReactions = ["👍", "❤️", "😂", "😮", "😢", "🎉"]

// MARK: - Reply snippet (mirrors format.js replySnippet)

// Summarise who's currently typing into a subtle one-liner — mirrors
// typingSummary in web/static/format.js so both clients read identically.
func typingSummary(_ names: [String]) -> String {
    let list = names.filter { !$0.isEmpty }
    if list.isEmpty { return "" }
    if list.count == 1 { return "\(list[0]) is typing…" }
    if list.count == 2 { return "\(list[0]) and \(list[1]) are typing…" }
    return "Several people are typing…"
}

func replySnippet(_ payload: MessagePayload, max: Int = 140) -> String {
    func clamp(_ s: String) -> String {
        guard s.count > max else { return s }
        let cut = s.prefix(max - 1).trimmingCharacters(in: .whitespaces)
        return cut + "…"
    }
    let text = (payload.text ?? "")
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty { return clamp(text) }
    if let a = payload.attachments?.first {
        if a.isImage { return "📷 Photo" }
        return clamp("📎 " + (a.name ?? "Attachment"))
    }
    return ""
}
