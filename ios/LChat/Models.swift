import Foundation

// A saved instance (workspace) on this device. Identity is per-instance: each
// instance gets its own ECDH P-256 keypair. The PRIVATE key is the load-bearing
// secret, so the whole struct lives in the Keychain (InstancesStore) — never
// UserDefaults. `userPriv` feeds the native ECIES unwrap (Crypto.swift) to open
// per-thread keys for the sidebar; it is NEVER handed to a webview, which only ever
// receives a single already-unwrapped thread key.
struct SavedInstance: Codable, Identifiable, Equatable {
    var origin: String        // scheme://host[:port] — the instance's URL
    var deviceToken: String   // transport auth (NOT a decryption key)
    var screenName: String    // our display name in this instance
    var userPub: String       // base64url raw (uncompressed) P-256 public key
    var userPriv: String      // base64url PKCS#8 private key — Keychain only
    var myUserId: String = "" // our roster user_id, resolved on first roster load
    var groupName: String = ""// cached instance name, for the switcher row

    // One identity per instance per device (v1). The origin is the stable handle.
    var id: String { origin }

    var baseURL: URL? { URL(string: origin) }

    /// A human label for the switcher until the real group name loads.
    var displayName: String { groupName.isEmpty ? (baseURL?.host ?? "lchat") : groupName }

    /// The server's host (dropping a leading www.), for the switcher subtitle.
    var hostLabel: String {
        let h = baseURL?.host ?? origin
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}

// ---- server JSON --------------------------------------------------------

// A thread as the server returns it (GET /api/threads). Opaque blobs only: the
// server can't read name_blob/last_blob or unwrap `wrapped`.
struct ServerThread: Codable {
    let id: String
    let kind: String          // "self" | "dm" | "group"
    var name_blob: String?
    var created_at: Int64?
    var wrapped: String?      // this user's thread key, wrapped to their pubkey
    var members: [String]?
    var last_blob: String?
    var last_at: Int64?
    var avatar: String?
    var pinned: Bool?
    var hidden: Bool?         // this user "closed" the chat (per-user, server-synced)
}

struct RosterEntry: Codable, Equatable {
    let user_id: String
    var label: String           // display name; decrypted from label_blob when present
    var label_blob: String?     // name encrypted under the instance key (server blanks `label` once set this way)
    let public_key: String
    var avatar: String?
    var is_agent: Bool? // an agent/bot helper, not a person (BOT badge in pickers)

    var isAgent: Bool { is_agent ?? false }
}

// GET /api/messages row (used here only to count unread; the feed is rendered by
// the webview). Opaque to the server.
struct ServerMessage: Codable, Identifiable {
    let id: Int64
    let created_at: Int64
    let blob: String
}

// ---- decrypted payloads (native decrypts only previews + group names) ----

// The decrypted message body — same shape chat.js builds before encrypt(). Native
// needs `name`/`text`/`attachments` for the sidebar preview line, and `uid` (the
// sender's user id, carried inside the ciphertext) to spot our own messages.
struct MessagePayload: Codable {
    var uid: String?
    var name: String?
    var text: String?
    var attachments: [Attachment]?
}

struct Attachment: Codable, Hashable {
    var id: String
    var name: String?
    var type: String?
    var isImage: Bool { type?.hasPrefix("image/") ?? false }
}

// A group's encrypted name payload (threads.name_blob decrypts to this).
struct GroupNamePayload: Codable { var name: String? }

// A self-thread's encrypted name payload. A bare "Notes" self-thread has none (or
// no `app`); a mini-app thread (To-do, Reminders, …) carries the app id, and —
// for threads created by newer web clients — its display title, so a new app needs
// no native change to be labelled correctly. (web: createAppThread in shell.js.)
struct AppThreadPayload: Codable { var app: String?; var title: String? }

// ---- sidebar view model -------------------------------------------------

// Where a native avatar circle fetches its photo: the encrypted blob id plus the
// AES key to open it — the instance key for a member's profile photo, the thread
// key for a group photo — and the transport bits to reach /api/blob. Pure data
// (no UIKit) so it can ride in the shared model; AvatarLoader turns it into an
// image. Mirrors avatarFor / threadAvatarFor in web/static/chat.js — the server
// only ever serves ciphertext, and the key never leaves the device.
struct AvatarSource: Equatable {
    var blobID: String
    var keyB64: String
    var baseURL: URL
    var token: String
}

// One row in the native thread sidebar — fully decrypted, ready to render.
struct Thread: Identifiable, Equatable {
    let id: String
    let kind: String          // "self" | "dm" | "group"
    var title: String         // "Notes" / the other person / the group name
    var preview: String       // last-message snippet
    var lastAt: Int64         // seconds; drives ordering + the relative time
    var unread: Bool
    var pinned: Bool          // user pinned this chat to the top (set on the web/Mac client)
    var hidden: Bool          // user "closed" this chat: dropped from the list, still findable in search
    var members: [String]
    var threadKeyB64: String  // unwrapped — handed to the webview to render the feed
    var avatar: AvatarSource? // the person's / group's photo, if one is set + we hold the key
}

// A one-line snippet for the sidebar: "Name: text" in groups, just text in DMs —
// mirrors previewText in web/static/chat.js.
func previewText(kind: String, payload: MessagePayload) -> String {
    var body = (payload.text ?? "")
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if body.isEmpty, let a = payload.attachments, !a.isEmpty { body = "📷 Photo" }
    if kind == "group", let n = payload.name, !n.isEmpty { return "\(n): \(body)" }
    return body
}
