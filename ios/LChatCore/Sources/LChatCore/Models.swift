import Foundation

// A saved instance (workspace) on this device. Identity is per-instance: each
// instance gets its own ECDH P-256 keypair. The PRIVATE key is the load-bearing
// secret, so the whole struct lives in the Keychain (InstancesStore) — never
// UserDefaults. `userPriv` feeds the native ECIES unwrap (Crypto.swift) to open
// per-thread keys for the sidebar; it is NEVER handed to a webview, which only ever
// receives a single already-unwrapped thread key.
public struct SavedInstance: Codable, Identifiable, Equatable, Hashable {
    public var origin: String        // scheme://host[:port] — the instance's URL
    public var deviceToken: String   // transport auth (NOT a decryption key)
    public var screenName: String    // our display name in this instance
    public var userPub: String       // base64url raw (uncompressed) P-256 public key
    public var userPriv: String      // base64url PKCS#8 private key — Keychain only
    // The member's post-quantum seed (base64url), the second key a hybrid
    // wrap needs (docs/pq-key-wrap.md). Optional: absent until minted, and
    // older saved lists decode without it. Keychain only, like userPriv.
    public var userPqPriv: String?
    public var myUserId: String = "" // our roster user_id, resolved on first roster load
    public var groupName: String = ""// cached instance name, for the switcher row
    // Whether this space is starred — it populates the rail; the rest collapse
    // under "More". Optional so old saved lists (no key) still decode. Synced to
    // the home vault's `starred` flag when signed in.
    public var starred: Bool?
    // Archived spaces hide from the rail AND the overflow list (reachable only
    // via the "…" menu's Archived group). Same optional/sync shape as starred.
    public var archived: Bool?
    // When this device gained the space (epoch ms) — compared against the home
    // vault's removal tombstones: a tombstone newer than addedAt means the space
    // was deleted on the home page after we got it, so sync drops it here and
    // never re-pushes it; an instance added AFTER the tombstone wins instead.
    // Optional so pre-tombstone lists decode; missing reads as 0 (older than
    // any tombstone) — exactly right for entries that predate the feature.
    public var addedAt: Double?

    public var isStarred: Bool { starred ?? false }
    public var isArchived: Bool { archived ?? false }

    public init(origin: String, deviceToken: String, screenName: String,
                userPub: String, userPriv: String,
                myUserId: String = "", groupName: String = "", starred: Bool? = nil,
                archived: Bool? = nil, addedAt: Double? = nil, userPqPriv: String? = nil) {
        self.origin = origin
        self.deviceToken = deviceToken
        self.screenName = screenName
        self.userPub = userPub
        self.userPriv = userPriv
        self.userPqPriv = userPqPriv
        self.myUserId = myUserId
        self.groupName = groupName
        self.starred = starred
        self.archived = archived
        self.addedAt = addedAt
    }

    // One identity per instance per device (v1). The origin is the stable handle.
    public var id: String { origin }

    public var baseURL: URL? { URL(string: origin) }

    /// The space's on-screen label: its name, else "Unnamed space" — 🤖 never
    /// its address (SpaceNaming). The API layer already maps the never-named
    /// default to "" (LChatAPI.chosenName), so a non-empty groupName here is
    /// always admin-chosen (or an old host-as-name stub, which reads unnamed).
    public var displayName: String { SpaceNaming.label(groupName, host: hostLabel) }

    /// The server's host (dropping a leading www.). 🤖 NOT a label — only for
    /// telling twin-named spaces apart (SpaceNaming.twinDetails) and matching.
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
    public var pin_order: Int?
    public var pinned: Bool?
    public var hidden: Bool?         // this user "closed" the chat (per-user, server-synced)
    public var dm_closed: Bool?      // an ended DM — the server refuses new messages for BOTH parties (#578)
    public var muted: Bool?          // this user muted the chat (per-user, server-synced; server skips its pushes)
    public var last_read_at: Int64?  // this user's read watermark (per-user, server-synced)
    public var reply_types: String?
    public var default_join: Bool?
    public var visibility: String?   // "open" for a community group anyone can join
    public var open_key: String?     // the thread key, encrypted under the instance key
    public var open_tier: String?    // access level gating the group ("" / nil = everyone)
}

public struct RosterEntry: Codable, Equatable {
    public let user_id: String
    public var label: String           // display name; decrypted from label_blob when present
    public var label_blob: String?     // name encrypted under the instance key (server blanks `label` once set this way)
    public let public_key: String
    // Key transparency (#573): HMAC of public_key under the invite secret T, so
    // a T-holder (the inviter) can verify the roster key wasn't substituted
    // (InviteCrypto.verifyBindMac). "" / nil for pre-KT or add-device members.
    public var bind_mac: String?
    public var avatar: String?
    public var is_agent: Bool? // an agent/bot helper, not a person (BOT badge in pickers)
    public var kind: String? = nil // "ai" = LLM-backed (AI badge); anything else = deterministic bot
    // "online" | "away" | "offline" — the effective state the server stamps on
    // the roster (internal/messenger/presence.go); kept live between refreshes by "presence" frames.
    public var presence: String? = nil
    // "admin" | "moderator" | "member" — who runs the space (internal/messenger/db.go RosterEntry).
    // Optional so payloads from older servers still decode; gates UI only (the
    // server re-checks the role on every admin API call).
    public var role: String? = nil

    public var description_blob: String? = nil
    public var avatar_alt_blob: String? = nil
    // Decrypted on-device with the space key, like label.
    public var about: String? = nil
    public var avatarAlt: String? = nil

    mutating func decryptProfileDetails(using key: GroupKey) {
        about = (description_blob?.isEmpty == false)
            ? try? key.decryptString(blob: description_blob!) : ""
        avatarAlt = (avatar_alt_blob?.isEmpty == false)
            ? try? key.decryptString(blob: avatar_alt_blob!) : nil
    }

    public var isAgent: Bool { is_agent ?? false }
    public var isAI: Bool { kind == "ai" }

    /// The live Eleven agent with no photo of its own wears the brand mark, the
    /// same face as the scripted welcome and setup chats. Mirrors avatarFor in
    /// web/static/avatars.js: one Eleven, not a stranger with an initial.
    public var wearsElevenMark: Bool {
        isAgent && (avatar ?? "").isEmpty && label.lowercased() == "eleven"
    }
}

// GET /api/messages row. The blob is opaque to the server; it may contain an
// encrypted reaction event (type="reaction"), which the client decrypts and folds
// into message reactions. edited_at marks server-side edits. A non-nil
// tombstone_of marks a delete tombstone (#581): the server hard-deleted that
// message id and left this empty row so forward catch-up conveys the delete —
// fold it exactly like the live "delete" frame (the tombstone_delete vector in
// chat.json pins this).
public struct ServerMessage: Codable, Identifiable {
    public let id: Int64
    public let created_at: Int64
    public let blob: String
    public var edited_at: Int64?
    public var tombstone_of: Int64?
}

// One emoji's tally on a message. Decodes both server shapes: history rows
// (ReactionView — has `mine`) and the live "reaction" broadcast (ReactionCount —
// no `mine`, the fan-out can't know the receiver; the client preserves its own).
public struct Reaction: Codable, Hashable, Sendable {
    public var emoji: String
    public var count: Int
    public var mine: Bool?

    public var isMine: Bool { mine ?? false }
}

// ---- decrypted payloads (native decrypts only previews + group names) ----

// The decrypted message body — the full envelope chat.js/shell.js build before
// encrypt(): the app event ({text, attachments?, replyTo?}) stamped with the
// sender's `name`, `uid` and `ts` (ms) by the host (shell.js emit), plus an
// optional content `type` (web/static/message.js — today's messages are
// untyped; typing hints ride ephemeral frames and never reach storage; reactions
// are type="reaction" and carry targetSid/emoji/on instead of text). The
// cross-implementation gate for this shape is chat.json in event-vectors.
public struct MessagePayload: Codable, Equatable, Sendable {
    public var type: String?    // content type; nil = legacy/untyped chat message; "reaction" = encrypted reaction event
    public var uid: String?
    public var name: String?
    public var text: String?
    public var ts: Int64?       // sender clock, ms (display uses the server's created_at)
    public var action: Bool?    // a /me-style app action line, not a bubble
    // Membership notices retain their wire markers so themes can hide them
    // without matching translated text or hiding ordinary app actions.
    public var join: [String]?
    public var left: Bool?
    public var attachments: [Attachment]?
    public var replyTo: ReplyRef?
    // A bot-authored card (Card.swift; web twin cards.js). Held as raw JSON
    // and validated at render time, so an unknown future card never fails the
    // payload decode — `text` stays its mandatory plain fallback.
    public var card: JSONValue?
    // An admin warning (issue #578): an ordinary DM message whose payload
    // carries warn:true — clients render the same bubble with a "notice from
    // an admin" framing. Inside the ciphertext, so the server can't tell a
    // warning from a hello. Vector: admin_warning_message in chat.json.
    public var warn: Bool?
    // Reaction event fields (type == "reaction"):
    public var targetSid: Int64?  // message id being reacted to
    public var targetUid: String? // the reacted-to message's AUTHOR — stamped by the
                                  // reacting client (inside the ciphertext, so the server
                                  // stays blind) so push handlers can show the reaction
                                  // only to the author; nil for legacy uid-less targets
    public var emoji: String?     // the reaction emoji
    public var on: Bool?          // true to add, false to remove
    // "Convert to thread" event fields (type == "threadconvert"): an inline
    // reply chain moved out of the transcript into a thread rooted at `root`.
    // The messages themselves are never rewritten (only their author may edit
    // one, and only briefly), so the conversion is its own encrypted event that
    // every client folds — the web twin is chat.js's chat.convert. `ids` is the
    // explicit set that moved, derived by the converting client from the quote
    // chain it could see, so no two clients disagree about what moved.
    public var root: Int64?
    public var ids: [Int64]?
    public var targetText: String? // a replySnippet of the reacted-to message, stamped by the
                                   // reacting client (inside the ciphertext) so the sidebar can
                                   // say "reacted 👍 to “buy milk”" for a thread built from
                                   // last_blob alone; nil on reactions sent before this shipped

    // Tamper-evidence gossip (docs/tamper-evidence.md, #573): the sender's
    // verified checkpoint head, `[seqTo, chain]`, riding inside the encrypted
    // payload so the server can neither read nor selectively strip it. Host
    // metadata, never chat content — read by the integrity monitor, then
    // ignored by rendering (the web strips it before folds; native just never
    // renders it). Optional, so it's absent on messages that don't gossip.
    public var _ckpt: CkptGossip?

    // Optimistic-send client id (web shell.js `_cid`): a per-message id the
    // sender tucks inside the ciphertext so the hub's broadcast carries it back
    // verbatim. It lets the sender pair its own echo with the optimistic copy it
    // showed on send and upgrade that copy in place (adopt the server id, clear
    // pending) instead of duplicating it. Host metadata, never chat content;
    // absent on messages sent before this shipped, and ignored by every peer but
    // the original sender. Vector contract: chat.json / EventVectorTests.
    public var _cid: String?

    /// Mirrors web/static/message.js acceptsMessageType: render untyped (legacy)
    /// and "chat" payloads; skip unknown future kinds rather than mis-render them.
    public var isRenderableChat: Bool { type == nil || type == "chat" }

    /// Reaction event: type == "reaction" with targetSid, emoji, uid, and on
    public var isReactionEvent: Bool { type == "reaction" }

    /// "Convert to thread": type == "threadconvert" with root and ids. Like a
    /// reaction it is neither renderable chat nor an app event, so a client
    /// that predates it drops the payload and keeps showing the chain inline.
    public var isThreadConvertEvent: Bool { type == "threadconvert" }
}

// The quoted-message reference riding inside a reply's payload — chat.js builds
// { id: <server message id>, name, snippet } when the composer stages a reply.
public struct ReplyRef: Codable, Hashable, Sendable {
    public var id: Int64?
    public var name: String?
    public var snippet: String?
    // A reply made IN a thread (the docked pane / the thread view's composer,
    // "Reply in thread"): it lives only in the thread, Slack-style — the main
    // feed shows the root with its "N replies" tally, never the reply itself.
    // Absent/false = an ordinary inline quote reply (the pre-thread wire
    // shape). The flag rides INSIDE replyTo, in the ciphertext; optional so
    // history without it round-trips byte-identically (nil encodes as absent,
    // like every other optional payload field). Vector: message_in_thread in
    // test/event-vectors/chat.json.
    public var thread: Bool?

    public init(id: Int64? = nil, name: String? = nil, snippet: String? = nil,
                thread: Bool? = nil) {
        self.id = id
        self.name = name
        self.snippet = snippet
        self.thread = thread
    }

    /// This ref flagged as a thread-only reply — what every thread-originated
    /// send stages. Only ever writes `true`: an unflagged ref stays nil, so the
    /// key never appears on the wire for plain replies.
    public func inThread() -> ReplyRef {
        var r = self
        r.thread = true
        return r
    }
}

public struct Attachment: Codable, Hashable, Sendable {
    public var id: String
    public var name: String?
    public var type: String?
    public var w: Int?          // image/video dimensions, for layout before the blob loads
    public var h: Int?
    public var size: Int64?     // bytes, for the file chip's sub-line
    public var poster: String?  // video poster frame's blob id
    public var dur: Double?     // video duration, seconds
    // BlurHash placeholder (blurha.sh) — derived from the image, so it's user
    // content and rides ONLY inside the encrypted payload, like w/h/name.
    public var bh: String?

    public init(id: String, name: String? = nil, type: String? = nil, w: Int? = nil, h: Int? = nil,
                size: Int64? = nil, poster: String? = nil, dur: Double? = nil, bh: String? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.w = w
        self.h = h
        self.size = size
        self.poster = poster
        self.dur = dur
        self.bh = bh
    }

    public var isImage: Bool { type?.hasPrefix("image/") ?? false }
    public var isVideo: Bool { type?.hasPrefix("video/") ?? false }
    public var isGIF: Bool { type == "image/gif" }   // what /gif posts (gif.js)
}

// A group's encrypted name payload (threads.name_blob decrypts to this).
public struct GroupNamePayload: Codable { public var name: String? }

// A self-thread's encrypted name payload. A bare "Notes" self-thread has none (or
// no `app`); a mini-app thread (To-do, Reminders, …) carries the app id, and —
// for threads created by newer web clients — its display title, so a new app needs
// no native change to be labelled correctly. (web: createAppThread in shell.js.)
public struct AppThreadPayload: Codable { public var app: String?; public var title: String? }

// An open group's open_key decrypts (under the instance key) to {k: <the
// thread key, base64url>} — written by createThread in web/static/shell.js.
public struct OpenKeyPayload: Codable { public var k: String }

// A community-directory row (GET /api/threads/open): enough to render and
// self-join an open group. name_blob decrypts with the thread key carried
// inside open_key; the server can open neither blob.
public struct OpenThreadRow: Codable {
    public let id: String
    public var name_blob: String?
    public var created_at: Int64?
    public var avatar: String?
    public var open_key: String
    public var member_count: Int?
    public var joined: Bool?
    public var default_join: Bool?
    public var open_tier: String?    // level gate ("" = everyone)
    public var tier_name: String?    // the gate's plaintext name, for honest locks
    public var eligible: Bool?       // whether WE may join (server-checked too)
}

// One access level from GET /api/tiers, personalised to this user (mirrors
// the web's Tier rows; names are plaintext space policy, like branding).
public struct TierRow: Codable, Identifiable {
    public let id: String
    public var name: String?
    public var wrapped: String?      // our copy of the level key (ECIES), if granted
    public var mine: Bool?
    public var members: [String]?
    public var have: [String]?
    // Paid access (layer 3), same fields the web reads off a Tier. price_cents>0
    // means the level is sellable; status/paid_until/grace_deadline describe THIS
    // member's own subscription (source='stripe'). Plaintext commerce config.
    public var price_cents: Int?
    public var currency: String?
    public var interval: String?         // 'month' | 'year'
    public var status: String?           // '' | 'active' | 'past_due' | 'canceled'
    public var paid_until: Int64?
    public var grace_deadline: Int64?

    public var visibility: String? = nil
    public var hidden: Bool? = nil

    /// A sellable level — a member can subscribe to it.
    public var sellable: Bool { (price_cents ?? 0) > 0 }
    /// The requesting member has (or recently had) a subscription here.
    public var subscribed: Bool { !(status ?? "").isEmpty }
    /// Price as "€5" (symbol-lite: falls back to the code when unknown), or nil.
    public var priceText: String? {
        guard let cents = price_cents, cents > 0 else { return nil }
        let amount = Double(cents) / 100
        let str = cents % 100 == 0 ? String(Int(amount)) : String(format: "%.2f", amount)
        let sym = ["usd": "$", "eur": "€", "gbp": "£"][(currency ?? "").lowercased()]
            ?? ((currency ?? "").uppercased() + " ")
        return sym + str
    }
    /// The billing period word for the price ("month" / "year").
    public var pricePer: String { interval == "year" ? "year" : "month" }
}

// A decrypted directory row, ready for the Discover list on either platform.
// A level-gated group we're not in stays SEALED: locked=true, the title is the
// honest placeholder ("A group for Coaches"), and there is nothing to join.
// keyPending: it's ours but the level key hasn't reached this device yet.
public struct DiscoverGroup: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let memberCount: Int
    public let joined: Bool
    public let defaultJoin: Bool
    public let locked: Bool
    public let keyPending: Bool
    public let tierName: String

    public init(id: String, title: String, memberCount: Int, joined: Bool, defaultJoin: Bool,
                locked: Bool = false, keyPending: Bool = false, tierName: String = "") {
        self.id = id
        self.title = title
        self.memberCount = memberCount
        self.joined = joined
        self.defaultJoin = defaultJoin
        self.locked = locked
        self.keyPending = keyPending
        self.tierName = tierName
    }
}

// An unfurled OpenGraph card for a posted URL (GET /api/unfurl — the one
// deliberate E2E exception: the server sees the URL, never message text).
public struct LinkPreview: Equatable {
    public let url: URL
    public let title: String
    public let description: String
    public let imageURL: URL?

    public init(url: URL, title: String, description: String, imageURL: URL?) {
        self.url = url
        self.title = title
        self.description = description
        self.imageURL = imageURL
    }
}

// ---- sidebar view model -------------------------------------------------

// Where a native avatar circle fetches its photo: the encrypted blob id plus the
// AES key to open it — the instance key for a member's profile photo, the thread
// key for a group photo — and the transport bits to reach /api/blob. Pure data
// (no UIKit) so it can ride in the shared model; AvatarLoader turns it into an
// image. Mirrors avatarFor / threadAvatarFor in web/static/chat.js — the server
// only ever serves ciphertext, and the key never leaves the device.
public struct AvatarSource: Equatable, Codable {
    public var blobID: String
    public var keyB64: String
    public var baseURL: URL
    public var token: String

    /// The token-gated ciphertext fetch URL — /api/blob/<id>?token=… . Blob ids
    /// are base64url (URL-safe), so the path component needs no extra escaping.
    public var url: URL? {
        if isElevenMark { return nil }
        var comps = URLComponents(
            url: baseURL.appending(path: "api/blob").appending(path: blobID),
            resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "token", value: token)]
        return comps?.url
    }

    /// A built-in image instead of an encrypted blob: the brand mark that
    /// RosterEntry.wearsElevenMark asks for. Riding in an AvatarSource means every
    /// avatar view shows it with no changes, because BlobImageLoader resolves it
    /// locally. A blob id is base64url, so it can never contain the ":" here.
    public static let elevenMarkID = "builtin:eleven-mark"
    public static func elevenMark(baseURL: URL) -> AvatarSource {
        AvatarSource(blobID: elevenMarkID, keyB64: "", baseURL: baseURL, token: "")
    }
    public var isElevenMark: Bool { blobID == Self.elevenMarkID }
}

// One row in the native thread sidebar — fully decrypted, ready to render.
// (ChatThread, not Thread: an unqualified `Thread` from a library would collide
// with Foundation's in every importing file.)
// Codable so ThreadListSnapshot can park the folded rows (Keychain — they
// carry thread keys) for instant re-entry into a space.
public struct ChatThread: Identifiable, Equatable, Codable {
    /// Eleven-the-guide's conversation threads (setup / welcome) — they wear
    /// the brand icon (ElevenBrand.icon) instead of an app glyph.
    public var isEleven: Bool { appId == "setup" || appId == "welcome" }
    public let id: String
    public let kind: String          // "self" | "dm" | "group"
    public var title: String         // "Notes" / the other person / the group name
    public var preview: String       // last-message snippet
    public var lastAt: Int64         // seconds; drives ordering + the relative time
    public var unread: Bool
    // The fold's "last message is yours" attribution — the `!lastMine` input
    // of the unread rule, carried so debug surfaces (ThreadDebug.swift) can
    // show why a dot is on. Optional so parked snapshots from before the
    // field decode; nil reads as unknown.
    public var lastMine: Bool? = nil
    public var pinned: Bool          // user pinned this chat to the top (set on the web/Mac client)
    public var hidden: Bool          // user "closed" this chat: dropped from the list, still findable in search
    public var dmClosed = false      // an ended DM (mutual, server-enforced): the composer gives way to the closed banner (#578)
    // User muted this chat: no unread dot, no notifications (the server skips
    // its pushes too). Optional so parked ThreadListSnapshot rows from before
    // the field decode — missing reads as unmuted, via isMuted.
    public var muted: Bool?
    public var members: [String]
    public var threadKeyB64: String  // unwrapped — handed to the webview to render the feed
    public var avatar: AvatarSource? // the person's / group's photo, if one is set + we hold the key
    public var isApp = false         // a mini-app self-thread (To-do, …): renders as its webview interface, never a raw native feed
    public var appId: String?        // the mini-app's id ("todo", "remind", …) when isApp
    public var glyph: String?        // the app's emoji face for lists/headers (apps have no member photo)
    public var badge: String?        // list chip: "AI" / "BOT" (a DM with a helper) or "APP" (mini-app thread)
    // The row's presence dot ("online" | "away"; nil = none) — set for DM/self
    // rows only, from the other member's (or your own) roster presence.
    public var presence: String? = nil

    // Optional for compatibility with older parked thread-list snapshots.
    public var groupName: String? = nil
    public var visibility: String? = nil
    public var openKey: String? = nil
    public var openTier: String? = nil
    public var defaultJoin: Bool? = nil
    public var pinOrder: Int? = nil
    public var replyTypes: String? = nil
    public var allowedReplyTypes: GroupReplyTypes {
        kind == "group" ? GroupReplyTypes(rawValue: replyTypes ?? "both") ?? .both : .both
    }


    public var isMuted: Bool { muted ?? false }
}

// A one-line snippet for the sidebar: "Name: text" in groups, just text in DMs —
// mirrors previewText in web/static/chat.js.
public func previewText(kind: String, payload: MessagePayload, mine: Bool = false,
                        actor: String = "") -> String {
    // A reaction event carries no text, so say what happened instead of
    // rendering an empty row (web twin: the reaction branch in previewText).
    // It names the actor itself, so it returns before the group prefix below.
    // `actor` is the caller's by-uid resolution — my name for them (#577), the
    // way the web resolves it; the payload's own `name` is only the fallback,
    // and it is EMPTY whenever the reacting device had no screen name to stamp
    // (which is what made these rows read "Someone reacted 👍").
    if payload.isReactionEvent {
        let who = actor.isEmpty ? (payload.name ?? "") : actor
        return reactionLine(mine ? "You" : who, payload)
    }
    // A conversion has no text either — same treatment, same reasons. The count
    // is what the FOLD would take, not what the payload asked for: a huge
    // crafted list is capped there, and the line must not claim more than moved.
    if payload.isThreadConvertEvent {
        let who = actor.isEmpty ? (payload.name ?? "") : actor
        return convertLine(mine ? "You" : who,
                           min(payload.ids?.count ?? 0, ChatFeedModel.maxConvertIDs))
    }
    // Through the markdown plain projection, never raw: raw text leaks the
    // composer's opt-out escapes as visible backslashes (\*lit\*), and shows
    // the marks the bubble renders as styling.
    var body = markdownPlainText(payload.text ?? "")
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if body.isEmpty, let a = payload.attachments, !a.isEmpty {
        // Match the web (previewText in shell.js): all-image → "📷 Photo(s)",
        // otherwise a file chip "📎 name" so a Word doc doesn't read as a photo.
        let n = a.count
        if a.allSatisfy({ $0.isImage }) {
            body = n > 1 ? "📷 \(n) photos" : "📷 Photo"
        } else {
            body = n > 1 ? "📎 \(n) files" : "📎 " + (a.first?.name ?? "File")
        }
    }
    // The group prefix takes the same by-uid resolution as the reaction line
    // above (web twin: previewText resolves `who` once, for both). So a group
    // row names the sender by MY name for them and survives a rename, instead
    // of quoting whatever the payload froze at send time — and a message from
    // a device with no screen name stops rendering as a bare ": hello".
    // An action line ("Ada waves") already names its actor: no prefix, or it
    // doubles up.
    let who = actor.isEmpty ? (payload.name ?? "") : actor
    if kind == "group", !who.isEmpty, payload.action != true { return "\(who): \(body)" }
    return body
}

public enum GroupReplyTypes: String, CaseIterable, Sendable {
    case quote, thread, both
    public var title: String {
        switch self {
        case .quote: return "Quote replies"
        case .thread: return "Threaded replies"
        case .both: return "Both"
        }
    }
    public var allowsQuote: Bool { self != .thread }
    public var allowsThread: Bool { self != .quote }
}
