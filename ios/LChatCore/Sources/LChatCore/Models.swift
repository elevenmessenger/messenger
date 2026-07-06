import Foundation

// A saved instance (workspace) on this device. Identity is per-instance: each
// instance gets its own ECDH P-256 keypair. The PRIVATE key is the load-bearing
// secret, so the whole struct lives in the Keychain (InstancesStore) — never
// UserDefaults. `userPriv` feeds the native ECIES unwrap (Crypto.swift) to open
// per-thread keys for the sidebar; it is NEVER handed to a webview, which only ever
// receives a single already-unwrapped thread key.
public struct SavedInstance: Codable, Identifiable, Equatable {
    public var origin: String        // scheme://host[:port] — the instance's URL
    public var deviceToken: String   // transport auth (NOT a decryption key)
    public var screenName: String    // our display name in this instance
    public var userPub: String       // base64url raw (uncompressed) P-256 public key
    public var userPriv: String      // base64url PKCS#8 private key — Keychain only
    public var myUserId: String = "" // our roster user_id, resolved on first roster load
    public var groupName: String = ""// cached instance name, for the switcher row

    public init(origin: String, deviceToken: String, screenName: String,
                userPub: String, userPriv: String,
                myUserId: String = "", groupName: String = "") {
        self.origin = origin
        self.deviceToken = deviceToken
        self.screenName = screenName
        self.userPub = userPub
        self.userPriv = userPriv
        self.myUserId = myUserId
        self.groupName = groupName
    }

    // One identity per instance per device (v1). The origin is the stable handle.
    public var id: String { origin }

    public var baseURL: URL? { URL(string: origin) }

    /// A human label for the switcher until the real group name loads.
    public var displayName: String { groupName.isEmpty ? (baseURL?.host ?? "lchat") : groupName }

    /// The server's host (dropping a leading www.), for the switcher subtitle.
    public var hostLabel: String {
        let h = baseURL?.host ?? origin
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}

// ---- server JSON --------------------------------------------------------

// A thread as the server returns it (GET /api/threads). Opaque blobs only: the
// server can't read name_blob/last_blob or unwrap `wrapped`.
public struct ServerThread: Codable {
    public let id: String
    public let kind: String          // "self" | "dm" | "group"
    public var name_blob: String?
    public var created_at: Int64?
    public var wrapped: String?      // this user's thread key, wrapped to their pubkey
    public var members: [String]?
    public var last_blob: String?
    public var last_at: Int64?
    public var avatar: String?
    public var pinned: Bool?
    public var hidden: Bool?         // this user "closed" the chat (per-user, server-synced)
}

public struct RosterEntry: Codable, Equatable {
    public let user_id: String
    public var label: String           // display name; decrypted from label_blob when present
    public var label_blob: String?     // name encrypted under the instance key (server blanks `label` once set this way)
    public let public_key: String
    public var avatar: String?
    public var is_agent: Bool? // an agent/bot helper, not a person (BOT badge in pickers)

    public var isAgent: Bool { is_agent ?? false }
}

// GET /api/messages row (used here only to count unread; the feed is rendered by
// the webview). Opaque to the server.
public struct ServerMessage: Codable, Identifiable {
    public let id: Int64
    public let created_at: Int64
    public let blob: String
}

// ---- decrypted payloads (native decrypts only previews + group names) ----

// The decrypted message body — same shape chat.js builds before encrypt(). Native
// needs `name`/`text`/`attachments` for the sidebar preview line, and `uid` (the
// sender's user id, carried inside the ciphertext) to spot our own messages.
public struct MessagePayload: Codable {
    public var uid: String?
    public var name: String?
    public var text: String?
    public var attachments: [Attachment]?
}

public struct Attachment: Codable, Hashable {
    public var id: String
    public var name: String?
    public var type: String?
    public var isImage: Bool { type?.hasPrefix("image/") ?? false }
}

// A group's encrypted name payload (threads.name_blob decrypts to this).
public struct GroupNamePayload: Codable { public var name: String? }

// A self-thread's encrypted name payload. A bare "Notes" self-thread has none (or
// no `app`); a mini-app thread (To-do, Reminders, …) carries the app id, and —
// for threads created by newer web clients — its display title, so a new app needs
// no native change to be labelled correctly. (web: createAppThread in shell.js.)
public struct AppThreadPayload: Codable { public var app: String?; public var title: String? }

// ---- sidebar view model -------------------------------------------------

// Where a native avatar circle fetches its photo: the encrypted blob id plus the
// AES key to open it — the instance key for a member's profile photo, the thread
// key for a group photo — and the transport bits to reach /api/blob. Pure data
// (no UIKit) so it can ride in the shared model; AvatarLoader turns it into an
// image. Mirrors avatarFor / threadAvatarFor in web/static/chat.js — the server
// only ever serves ciphertext, and the key never leaves the device.
public struct AvatarSource: Equatable {
    public var blobID: String
    public var keyB64: String
    public var baseURL: URL
    public var token: String
}

// One row in the native thread sidebar — fully decrypted, ready to render.
// (ChatThread, not Thread: an unqualified `Thread` from a library would collide
// with Foundation's in every importing file.)
public struct ChatThread: Identifiable, Equatable {
    public let id: String
    public let kind: String          // "self" | "dm" | "group"
    public var title: String         // "Notes" / the other person / the group name
    public var preview: String       // last-message snippet
    public var lastAt: Int64         // seconds; drives ordering + the relative time
    public var unread: Bool
    public var pinned: Bool          // user pinned this chat to the top (set on the web/Mac client)
    public var hidden: Bool          // user "closed" this chat: dropped from the list, still findable in search
    public var members: [String]
    public var threadKeyB64: String  // unwrapped — handed to the webview to render the feed
    public var avatar: AvatarSource? // the person's / group's photo, if one is set + we hold the key
}

// A one-line snippet for the sidebar: "Name: text" in groups, just text in DMs —
// mirrors previewText in web/static/chat.js.
public func previewText(kind: String, payload: MessagePayload) -> String {
    var body = (payload.text ?? "")
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if body.isEmpty, let a = payload.attachments, !a.isEmpty { body = "📷 Photo" }
    if kind == "group", let n = payload.name, !n.isEmpty { return "\(n): \(body)" }
    return body
}
