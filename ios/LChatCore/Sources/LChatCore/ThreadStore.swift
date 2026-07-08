import Foundation
import SwiftUI

// The per-instance sidebar model. Fetches the thread list, unwraps each thread's
// key *natively* (ECIES, via the user private key in the Keychain), and decrypts
// just enough — group names + last-message previews — to render the sidebar. The
// message feed itself is rendered by the webview, handed only the active thread's
// already-unwrapped key (ThreadStore never gives the webview the private key).
@MainActor
public final class ThreadStore: ObservableObject {
    @Published public var threads: [ChatThread] = []
    @Published public var instanceName: String = ""
    @Published public var loading = false
    @Published public var loadError: String?

    @Published public var roster: [RosterEntry] = []  // joined members (for the new-chat picker)

    public let instance: SavedInstance
    public private(set) var myUserId: String
    private var instanceKeyB64: String?      // for member avatars (optional)
    private var rosterLabels: [String: String] = [:]

    private var api: LChatAPI? {
        guard let base = instance.baseURL else { return nil }
        return LChatAPI(baseURL: base, token: instance.deviceToken)
    }

    public init(instance: SavedInstance) {
        self.instance = instance
        self.myUserId = instance.myUserId
    }

    /// The unwrapped instance key (base64url), handed to the webview so it can show
    /// member profile photos. nil until loaded / if we haven't been granted it.
    public func instanceKey() -> String? { instanceKeyB64 }

    /// The photo source for a roster member — their profile photo (instance-key
    /// encrypted), or nil if they have none / we lack the key or address. For the
    /// new-chat picker. Mirrors avatarFor in web/static/chat.js.
    public func avatarSource(for entry: RosterEntry) -> AvatarSource? {
        memberAvatar(entry.avatar)
    }

    // A member's profile photo (instance key), from their blob id. Shared by the
    // picker and the DM/self thread rows built in refresh().
    private func memberAvatar(_ blobID: String?) -> AvatarSource? {
        guard let blobID, !blobID.isEmpty, let key = instanceKeyB64,
              let base = instance.baseURL else { return nil }
        return AvatarSource(blobID: blobID, keyB64: key, baseURL: base, token: instance.deviceToken)
    }

    // A thread row's avatar: a group's own photo (thread key) or, for a DM/self
    // chat, the person's profile photo (instance key) — the web list's
    // group→threadAvatarFor, dm/self→avatarFor split (web/static/chat.js).
    private func avatarSource(kind: String, threadAvatar: String?, threadKey: Data,
                              members: [String], rosterAvatars: [String: String]) -> AvatarSource? {
        switch kind {
        case "group":
            guard let blob = threadAvatar, !blob.isEmpty, let base = instance.baseURL else { return nil }
            return AvatarSource(blobID: blob, keyB64: threadKey.base64urlEncodedString(),
                                baseURL: base, token: instance.deviceToken)
        case "self":
            return memberAvatar(rosterAvatars[myUserId])
        default: // dm
            let other = members.first { $0 != myUserId } ?? ""
            return memberAvatar(rosterAvatars[other])
        }
    }

    public func refresh() async {
        guard let api else { loadError = "This instance's address is invalid."; return }
        loading = true
        defer { loading = false }

        await api.ensurePubkey(instance.userPub)

        var people = await api.roster()
        if myUserId.isEmpty, let me = people.first(where: { $0.public_key == instance.userPub }) {
            myUserId = me.user_id
        }

        var instanceGroupKey: GroupKey?
        if let wrapped = await api.instanceKeyWrapped(),
           let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: instance.userPriv) {
            instanceKeyB64 = raw.base64urlEncodedString()
            instanceGroupKey = try? GroupKey(rawKey: raw)
        }

        // Screen names arrive encrypted under the instance key (label_blob); the
        // server blanks the plaintext `label` once a name is set that way, so
        // without this the sidebar shows people (and DM titles) as empty. Decrypt
        // into `.label` — bots / not-yet-migrated people keep their plaintext one.
        // Mirrors decryptRosterLabels in web/static/chat.js.
        if let ik = instanceGroupKey {
            for i in people.indices {
                guard let blob = people[i].label_blob, !blob.isEmpty,
                      let name = try? ik.decryptString(blob: blob), !name.isEmpty else { continue }
                people[i].label = name
            }
        }
        roster = people
        rosterLabels = Dictionary(people.map { ($0.user_id, $0.label) }, uniquingKeysWith: { a, _ in a })
        // Member profile-photo blob ids, for DM/self avatars (decrypted under the
        // instance key, like the labels above). Groups use their own thread key.
        let rosterAvatars = Dictionary(
            people.compactMap { e in e.avatar.map { (e.user_id, $0) } },
            uniquingKeysWith: { a, _ in a })

        instanceName = await api.groupName()

        let serverThreads = await api.threads()
        // The per-thread key unwrap is a P-256 ECDH agreement — milliseconds
        // EACH, and refresh() fires on any instance activity via the live
        // sockets. On the main actor that was the remaining intermittent
        // scroll stall; unwrap the whole batch detached, then fold cheaply.
        let priv = instance.userPriv
        let unwrappedKeys: [String: Data] = await Task.detached(priority: .userInitiated) {
            var out: [String: Data] = [:]
            for t in serverThreads {
                guard let wrapped = t.wrapped, !wrapped.isEmpty,
                      let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: priv)
                else { continue }
                out[t.id] = raw
            }
            return out
        }.value

        var rows: [ChatThread] = []
        for t in serverThreads {
            // No usable key → can't decrypt anything about this thread; skip it.
            guard let raw = unwrappedKeys[t.id] else { continue }
            let key = try? GroupKey(rawKey: raw)
            var preview = ""
            var lastMine = false
            if let lb = t.last_blob, !lb.isEmpty, let key,
               let p = try? key.decryptJSON(MessagePayload.self, blob: lb) {
                preview = previewText(kind: t.kind, payload: p)
                // A chat whose latest message is ours isn't unread — sending from
                // any device means we've read it. Old payloads have no uid; fall
                // back to the screen name (mirrors ownMessage in web/static/ui.js).
                if let uid = p.uid, !myUserId.isEmpty {
                    lastMine = uid == myUserId
                } else if let n = p.name, !n.isEmpty {
                    lastMine = n == rosterLabels[myUserId]
                }
            }
            // An app thread with no activity yet shows its blurb instead of a
            // blank, vertically-centred title (the row layout top-aligns the
            // moment there's a subtitle) — same intent as the web sidebar.
            if preview.isEmpty, let app = appId(t, key: key), let blurb = Self.appDescriptions[app] {
                preview = blurb
            }
            let lastAt = t.last_at ?? 0
            // Fold the server's read watermark (advanced by ANY of this user's
            // devices) into the local one — reading a chat on the phone clears
            // the dot here too. Forward-only, like the server: a stale local
            // value advances, a newer one (this device read something the
            // server hasn't confirmed yet) stands.
            serverReadMarks[t.id] = max(serverReadMarks[t.id] ?? 0, t.last_read_at ?? 0)
            if let sm = t.last_read_at, sm > ReadState.lastSeen(instance: instance.id, thread: t.id) {
                ReadState.setLastSeen(instance: instance.id, thread: t.id, at: sm)
            }
            // Park the key + decrypted title for the notification extension: a
            // push's ciphertext is decrypted on-device against this store.
            SharedThreadKeys.save(threadID: t.id, entry: .init(
                key: raw, title: threadTitle(t, key: key),
                origin: instance.origin, group: t.kind == "group"))
            rows.append(ChatThread(
                id: t.id,
                kind: t.kind,
                title: threadTitle(t, key: key),
                preview: preview,
                lastAt: lastAt,
                unread: Self.isUnread(lastAt: lastAt, lastMine: lastMine,
                                      seen: ReadState.lastSeen(instance: instance.id, thread: t.id),
                                      manualUnreadAt: ReadState.manualUnreadAt(instance: instance.id, thread: t.id)),
                pinned: t.pinned ?? false,
                hidden: t.hidden ?? false,
                members: t.members ?? [],
                threadKeyB64: raw.base64urlEncodedString(),
                // App threads show the app's emoji face — a self-thread's
                // member photo (your own) would be wrong there.
                avatar: isAppThread(t, key: key) ? nil
                    : avatarSource(kind: t.kind, threadAvatar: t.avatar, threadKey: raw,
                                   members: t.members ?? [], rosterAvatars: rosterAvatars),
                isApp: isAppThread(t, key: key),
                appId: appId(t, key: key),
                glyph: appId(t, key: key).map { Self.appGlyphs[$0] ?? "▦" },
                badge: threadBadge(t, key: key)
            ))
        }
        // Pinned chats first, then most-recent activity — mirrors the web list.
        // Closed (hidden) chats stay in the array — ThreadListView drops them from
        // the default view but reveals them in search, so they can be reopened.
        rows.sort(by: Self.order)
        threads = rows
    }

    // Pinned chats first, then most-recent activity — mirrors the web list.
    public static func order(_ a: ChatThread, _ b: ChatThread) -> Bool {
        (a.pinned != b.pinned) ? a.pinned : a.lastAt > b.lastAt
    }

    /// Pin or unpin a chat: update locally (re-sorting so it floats/settles), then
    /// tell the server. The flag is per-user and syncs to the user's other devices.
    public func setPinned(_ thread: ChatThread, _ pinned: Bool) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }) else { return }
        threads[i].pinned = pinned
        threads.sort(by: Self.order)
        Task { await api?.setPinned(thread: thread.id, pinned: pinned) }
    }

    /// Close (hidden=true) or reopen (hidden=false) a chat. ThreadListView hides
    /// closed chats from the default list; the row stays in the store so search can
    /// still surface it. Syncs to the user's other devices via the server flag.
    public func setHidden(_ thread: ChatThread, _ hidden: Bool) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }) else { return }
        threads[i].hidden = hidden
        Task { await api?.setHidden(thread: thread.id, hidden: hidden) }
    }

    /// Opening a closed chat reopens it (locally + server) — mirrors the web's
    /// openThread. A no-op for chats that aren't hidden.
    public func reopenIfHidden(_ thread: ChatThread) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }), threads[i].hidden else { return }
        setHidden(threads[i], false)
    }

    // Start a chat with the given other members (empty = a "Notes" self thread, one =
    // DM, more = group). Generates a fresh thread key, wraps it to every member
    // (including us) via ECIES, encrypts the group name, and creates the thread; the
    // server dedupes DMs. Returns the thread id (refreshing the list), or nil on error.
    public func createChat(memberIDs others: [String], groupName: String?) async -> String? {
        guard let api, !myUserId.isEmpty else {
            loadError = "Couldn't determine your identity yet — try again in a moment."
            return nil
        }
        var ids = Set(others)
        ids.insert(myUserId)

        // Public keys for everyone in the thread (ourselves from the instance keypair).
        var pubs = [myUserId: instance.userPub]
        for e in roster where ids.contains(e.user_id) { pubs[e.user_id] = e.public_key }
        guard ids.allSatisfy({ pubs[$0] != nil }) else {
            loadError = "Couldn't find a key for everyone selected."
            return nil
        }

        let raw = ECIES.randomAESKey()
        let kind = others.isEmpty ? "self" : (others.count == 1 ? "dm" : "group")
        var nameBlob = ""
        if kind == "group", let n = groupName?.trimmingCharacters(in: .whitespaces), !n.isEmpty,
           let key = try? GroupKey(rawKey: raw) {
            nameBlob = (try? key.encryptJSON(["name": n])) ?? ""
        }

        var members: [[String: String]] = []
        for id in ids {
            guard let pub = pubs[id], let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: pub) else {
                loadError = "Couldn't wrap the chat key."
                return nil
            }
            members.append(["user_id": id, "wrapped": wrapped])
        }

        guard let tid = await api.createThread(kind: kind, nameBlob: nameBlob, members: members) else {
            loadError = "Couldn't start the chat. Try again."
            return nil
        }
        await refresh()
        return tid
    }

    /// App-level tap for a chat being marked read. The core stays
    /// platform-neutral: iOS points this at PushManager.clearDelivered (so
    /// reading a chat clears its delivered notifications, PR #260); the Mac
    /// has no per-thread notification-centre entries yet.
    public static var onMarkRead: ((String) -> Void)?

    // The server's last-known read watermark per thread, so markRead only POSTs
    // when it actually advances the synced mark (opening an already-read chat,
    // or a refresh-tail re-mark, stays a local no-op).
    private var serverReadMarks: [String: Int64] = [:]

    // The one unread rule, shared by refresh() and applyReadFrame(): someone
    // else's message newer than the watermark — or an explicit device-local
    // mark-as-unread of exactly the current newest message (a newer arrival or
    // the watermark passing it retires the manual flag naturally).
    nonisolated static func isUnread(lastAt: Int64, lastMine: Bool, seen: Int64, manualUnreadAt: Int64) -> Bool {
        !lastMine && (lastAt > seen || manualUnreadAt == lastAt)
    }

    /// Clear a thread's unread state once it's opened — locally, and via the
    /// server to the user's other devices ("read here, read everywhere").
    public func markRead(_ thread: ChatThread) {
        ReadState.setManualUnread(instance: instance.id, thread: thread.id, at: 0)
        ReadState.setLastSeen(instance: instance.id, thread: thread.id, at: thread.lastAt)
        if let i = threads.firstIndex(where: { $0.id == thread.id }) { threads[i].unread = false }
        Self.onMarkRead?(thread.id)
        if thread.lastAt > (serverReadMarks[thread.id] ?? 0) {
            serverReadMarks[thread.id] = thread.lastAt
            let (tid, at) = (thread.id, thread.lastAt)
            Task { await api?.setRead(thread: tid, lastReadAt: at) }
        }
    }

    /// markRead's toggle partner: flag the newest message as deliberately
    /// unread again. Device-local by design — the server mark is forward-only
    /// (and the web has no mark-unread), so the flag lives beside the watermark
    /// rather than in it and survives the server fold on refresh.
    public func markUnread(_ thread: ChatThread) {
        ReadState.setManualUnread(instance: instance.id, thread: thread.id, at: thread.lastAt)
        if let i = threads.firstIndex(where: { $0.id == thread.id }) { threads[i].unread = true }
    }

    /// A "read" frame — this user's watermark advanced on another of their
    /// devices (the server routes these to the owner's connections only). Fold
    /// it in and clear the row's dot if the mark covers the newest message.
    public func applyReadFrame(threadID: String, lastReadAt: Int64) {
        serverReadMarks[threadID] = max(serverReadMarks[threadID] ?? 0, lastReadAt)
        if lastReadAt > ReadState.lastSeen(instance: instance.id, thread: threadID) {
            ReadState.setLastSeen(instance: instance.id, thread: threadID, at: lastReadAt)
        }
        guard let i = threads.firstIndex(where: { $0.id == threadID }),
              threads[i].unread, threads[i].lastAt <= lastReadAt else { return }
        // Reading it anywhere trumps a manual unread left on this device.
        ReadState.setManualUnread(instance: instance.id, thread: threadID, at: 0)
        threads[i].unread = false
    }

    // Built-in mini-app display titles, for app-threads created before the title was
    // stored in name_blob (newer ones carry their own). Keep in sync with each app's
    // `title` in web/static/apps/*.js.
    private static let appTitles: [String: String] = [
        "todo": "To-do", "remind": "Reminders", "poll": "Poll",
        "bookmarks": "Bookmarks", "board": "Whiteboard", "chat": "Chat",
        "connect": "Integrations", "dnsimple": "DNSimple", "admin": "Admin",
    ]

    // Each app's emoji face — the sidebar/list avatar, mirroring the `glyph`
    // in web/static/apps/*.js (keep in sync like appTitles). The web and native
    // faces must match, so a service looks the same on every surface.
    private static let appGlyphs: [String: String] = [
        "todo": "✓", "remind": "⏰", "poll": "📊",
        "bookmarks": "🔖", "board": "🎨", "chat": "💬", "admin": "🛠️",
        "connect": "🔌", "dnsimple": "🌐",
    ]

    // A one-line "what you'd do here" blurb, shown as the sidebar subtitle for an
    // app thread with no activity yet — instead of a lonely, vertically-centred
    // title. Mirrors each app's `blurb` in web/static/apps/*.js (keep in sync).
    private static let appDescriptions: [String: String] = [
        "todo": "Create a to-do list", "remind": "Set a reminder",
        "poll": "Start a poll", "bookmarks": "Save a bookmark",
        "board": "Sketch on a whiteboard", "connect": "Connect third-party services",
    ]

    /// The personal apps a picker can offer (New chat's APPS section) —
    /// open-or-create via openOrCreateAppThread.
    public static let personalApps: [(id: String, title: String, glyph: String)] = [
        ("todo", "To-do", "✓"), ("remind", "Reminders", "⏰"), ("poll", "Poll", "📊"),
        ("bookmarks", "Bookmarks", "🔖"), ("board", "Whiteboard", "🎨"),
    ]

    /// Add people to a group: wrap the EXISTING thread key to each newcomer's
    /// public key and register them (mirrors the web's member sheet). Returns
    /// the ids actually added.
    public func addMembers(_ thread: ChatThread, userIDs: [String]) async -> [String] {
        guard let api, let raw = Data(base64urlEncoded: thread.threadKeyB64) else { return [] }
        var added: [String] = []
        for id in userIDs {
            guard let pub = roster.first(where: { $0.user_id == id })?.public_key,
                  let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: pub),
                  await api.addMember(thread: thread.id, userID: id, wrapped: wrapped)
            else { continue }
            added.append(id)
        }
        if !added.isEmpty { await refresh() }
        return added
    }

    /// Invite a brand-new person straight into a DM (the web's inviteSomeone):
    /// generate the DM key, wrap it to US (so we hold it) and to the invite
    /// secret (so the joiner recovers it); the server stores only blobs. The
    /// secret rides ONLY in the returned link's #fragment.
    public func inviteSomeone(name: String) async -> (link: String?, error: String?) {
        guard let api else { return (nil, "not connected") }
        guard let ikB64 = instanceKeyB64, let ik = try? GroupKey(base64url: ikB64) else {
            return (nil, "still setting up — try again in a moment")
        }
        let t = InviteCrypto.randomSecret()
        let raw = ECIES.randomAESKey()
        let b64 = raw.base64urlEncodedString()
        guard let derived = try? InviteCrypto.derive(t),
              let selfWrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: instance.userPub),
              let wrapped = try? derived.wrapKey.encryptJSON(["threadKey": b64]),
              let labelBlob = try? ik.encryptJSON(name) else {
            return (nil, "couldn't build the invite")
        }
        let r = await api.createUserInvite(labelBlob: labelBlob, id: derived.id,
                                           wrapped: wrapped, selfWrapped: selfWrapped,
                                           claimHash: derived.claimHash)
        guard r.threadID != nil else { return (nil, r.error) }
        await refresh()
        let link = instance.origin + "/join/join#" + InviteCrypto.fragment(t, name: name)
        return (link, nil)
    }

    /// Change your display name across the instance: encrypted under the
    /// instance key (the web's publishMyLabel). Callers should also persist
    /// the new name into the SavedInstance so outgoing payloads carry it.
    @discardableResult
    public func setScreenName(_ name: String) async -> Bool {
        guard let api, let ikB64 = instanceKeyB64,
              let ik = try? GroupKey(base64url: ikB64),
              let blob = try? ik.encryptJSON(name) else { return false }
        let ok = await api.postLabel(labelBlob: blob)
        if ok { await refresh() }
        return ok
    }

    /// Rename a group (encrypted under its own thread key, like the web).
    @discardableResult
    public func renameGroup(_ thread: ChatThread, to name: String) async -> Bool {
        guard let api, let raw = Data(base64urlEncoded: thread.threadKeyB64),
              let key = try? GroupKey(rawKey: raw),
              let blob = try? key.encryptJSON(["name": name]) else { return false }
        let ok = await api.setThreadName(thread: thread.id, nameBlob: blob)
        if ok { await refresh() }
        return ok
    }

    /// The user's personal thread for a mini-app, created on first use —
    /// mirrors shell.js createAppThread: a `self` thread whose name_blob is
    /// the ENCRYPTED {app, title}, key wrapped only to us.
    public func openOrCreateAppThread(app: String, title: String) async -> String? {
        if let existing = threads.first(where: { $0.appId == app }) { return existing.id }
        guard let api, !myUserId.isEmpty else { return nil }
        let raw = ECIES.randomAESKey()
        guard let key = try? GroupKey(rawKey: raw),
              let nameBlob = try? key.encryptJSON(["app": app, "title": title]),
              let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: instance.userPub) else {
            return nil
        }
        guard let tid = await api.createThread(kind: "self", nameBlob: nameBlob,
                                               members: [["user_id": myUserId, "wrapped": wrapped]]) else {
            return nil
        }
        await refresh()
        return tid
    }

    // The list chip beside a thread's title, mirroring the web's badges: APP
    // for a mini-app thread, AI/BOT for a DM whose other member is a helper
    // (shell.js agentTag: kind "ai" = AI, otherwise BOT).
    private func threadBadge(_ t: ServerThread, key: GroupKey?) -> String? {
        if isAppThread(t, key: key) { return "APP" }
        guard t.kind == "dm" else { return nil }
        let other = (t.members ?? []).first { $0 != myUserId } ?? ""
        guard let entry = roster.first(where: { $0.user_id == other }), entry.isAgent else { return nil }
        return entry.isAI ? "AI" : "BOT"
    }

    // A mini-app self-thread: kind "self" whose encrypted name_blob carries an
    // app id. These render as the app's own webview interface ("Apps stay
    // WKWebView"), never as a raw native event-log feed.
    private func appId(_ t: ServerThread, key: GroupKey?) -> String? {
        guard t.kind == "self", let nb = t.name_blob, !nb.isEmpty, let key,
              let p = try? key.decryptJSON(AppThreadPayload.self, blob: nb),
              let app = p.app, !app.isEmpty else { return nil }
        return app
    }

    private func isAppThread(_ t: ServerThread, key: GroupKey?) -> Bool {
        appId(t, key: key) != nil
    }

    private func threadTitle(_ t: ServerThread, key: GroupKey?) -> String {
        switch t.kind {
        case "self":
            // A self-thread is either the user's own "Notes" or a mini-app thread.
            // The app id (and, from newer clients, its title) rides encrypted in
            // name_blob — the server can't tell them apart — so decrypt to find out.
            // Prefer the blob's title (future apps need no native change), then the
            // known-app map, then a prettified id; a bare self-thread is "Notes".
            if let nb = t.name_blob, !nb.isEmpty, let key,
               let p = try? key.decryptJSON(AppThreadPayload.self, blob: nb),
               let app = p.app, !app.isEmpty {
                // Built-in apps take their name from the catalog, so renaming an
                // app (e.g. Connected services → Integrations) reaches existing
                // threads too — matching the web, where displayName() also reads
                // the catalog title. Unknown/custom apps keep the stored title.
                return Self.appTitles[app] ?? p.title ?? app.capitalized
            }
            return "Notes"
        case "dm":
            let other = (t.members ?? []).first { $0 != myUserId } ?? ""
            return rosterLabels[other] ?? "Someone"
        default:
            if let nb = t.name_blob, !nb.isEmpty, let key,
               let p = try? key.decryptJSON(GroupNamePayload.self, blob: nb),
               let n = p.name, !n.isEmpty {
                return n
            }
            // Unnamed group: title from the other members' names — mirrors
            // autoGroupTitle in web/static/format.js exactly.
            let names = (t.members ?? []).filter { $0 != myUserId }
                .compactMap { rosterLabels[$0] }.filter { !$0.isEmpty }
            return Self.autoGroupTitle(names)
        }
    }

    // "A" / "A & B" / "A, B & C" / "A, B & N more" — keep in lockstep with
    // format.js's autoGroupTitle so a chat is called the same thing everywhere.
    public static func autoGroupTitle(_ names: [String]) -> String {
        switch names.count {
        case 0: return "Group"
        case 1: return names[0]
        case 2: return "\(names[0]) & \(names[1])"
        case 3: return "\(names[0]), \(names[1]) & \(names[2])"
        default: return "\(names[0]), \(names[1]) & \(names.count - 2) more"
        }
    }
}

// Per-thread read state (last-seen message time). Just timestamps — no secrets —
// so UserDefaults is fine (the keys + private material stay in the Keychain).
// Public: the iOS screen reads the pre-tap watermark to anchor unreads.
// The local value is a floor: refresh() folds the server's synced watermark
// forward into it, so reads on the user's other devices land here too.
public enum ReadState {
    private static func key(_ instance: String, _ thread: String) -> String {
        "lchat.seen|\(instance)|\(thread)"
    }
    public static func lastSeen(instance: String, thread: String) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: key(instance, thread)))
    }
    public static func setLastSeen(instance: String, thread: String, at: Int64) {
        UserDefaults.standard.set(Int(at), forKey: key(instance, thread))
    }

    // A deliberate device-local "mark as unread": the lastAt of the message it
    // was applied to (0 = none). Kept beside the watermark, not inside it — the
    // server fold is forward-only and would immediately erase a wound-back
    // timestamp. Retires itself once anything newer arrives (the stored value
    // stops matching the thread's lastAt).
    private static func unreadKey(_ instance: String, _ thread: String) -> String {
        "lchat.unread|\(instance)|\(thread)"
    }
    public static func manualUnreadAt(instance: String, thread: String) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: unreadKey(instance, thread)))
    }
    public static func setManualUnread(instance: String, thread: String, at: Int64) {
        if at <= 0 {
            UserDefaults.standard.removeObject(forKey: unreadKey(instance, thread))
        } else {
            UserDefaults.standard.set(Int(at), forKey: unreadKey(instance, thread))
        }
    }
}
