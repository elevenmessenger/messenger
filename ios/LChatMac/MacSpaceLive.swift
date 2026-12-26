import AppKit
import Combine
import LChatCore
import UserNotifications

// 🤖 One space's LIVE half, owned outside the view tree: its ThreadStore, the
// instance-wide socket that keeps it current, and the frame handler that
// socket drives (banners, presence, read/close folds, the instance-key
// self-heal, app refreshes, the debounced sidebar refresh). These used to
// live on NativeChatView, which made the mounted pane the socket's only
// owner — so RootView could never unmount a space without silencing it, and
// every space visited stayed mounted for the session. Holding them here lets
// RootView mount the heavy view tree for just a few recent spaces while every
// space with a live object keeps delivering. The view borrows `store` and
// reports what's on screen (`isActive`, `lastThreadID`); it never opens or
// stops the socket.
@MainActor
final class MacSpaceLive {
    let instance: SavedInstance
    let store: ThreadStore
    // 🤖 nonisolated(unsafe) only so deinit can stop it: the URLSession retains
    // the socket as its delegate, so a socket nobody stops never deallocates
    // (and never stops). Touched on the main thread like everything else here.
    nonisolated(unsafe) private var liveSocket: ChatSocket?
    private var refreshPending = false

    // 🤖 The chat this space last had open, so a remounted pane lands back on it
    // instead of re-running the setup → welcome → first-thread pick.
    var lastThreadID: String?
    // 🤖 Whether this space's pane is the one on screen — the debounced refresh
    // marks the open chat read only then. The view clears it when it unmounts.
    var isActive = false

    private var watching: AnyCancellable?

    init(instance: SavedInstance) {
        self.instance = instance
        self.store = ThreadStore(instance: instance)
        // 🤖 Whether they run this space, for the list in Settings. The store
        // says before the roster has changed, so it's read a turn later.
        watching = store.$roster.receive(on: RunLoop.main).sink { [weak store] _ in
            guard let store, !store.roster.isEmpty else { return }
            AdminSpaces.shared.note(store.instance.id, runs: store.isAdmin)
        }
    }

    deinit { liveSocket?.stop() }

    // 🤖 The remembered chat, if it still exists to land on ("space:" ids are
    // space apps, which never appear in the thread list).
    var restorableThreadID: String? {
        guard let id = lastThreadID else { return nil }
        if id.hasPrefix("space:") || store.threads.contains(where: { $0.id == id }) { return id }
        return nil
    }

    /// 🤖 For tests: whether anything keeps it current.
    var hasSocket: Bool { liveSocket != nil }

    func stop() {
        liveSocket?.stop()
        liveSocket = nil
    }

    // ---- live sidebar ------------------------------------------------------

    // One instance-wide socket keeps the SIDEBAR live: the hub fans every
    // thread's frames to us anyway, so any stored-message activity just
    // schedules a (debounced) roster/thread refresh for previews + unread.
    func startLive() {
        guard liveSocket == nil, let base = instance.baseURL else { return }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { [weak self] frame in self?.handle(frame) }
        socket?.start()
        liveSocket = socket
    }

    private func handle(_ frame: ChatSocket.Frame) {
#if DEBUG
        // Every frame for the instance lands on this one socket — feed the
        // Debug Events windows before any routing/early return. The store
        // rides along for thread keys (payloads display decrypted).
        ThreadEventLog.shared.record(frame, store: store)
#endif
        AdminUpdates.shared.heard(frame, in: store) // 🤖 a report, somebody asking
        // Presence needs no refetch — fold the transition straight into the
        // store (rows re-render off the published change).
        if frame.type == "presence", let uid = frame.user_id, let state = frame.presence {
            store.applyPresence(userID: uid, state: state)
            return
        }
        // Read on another of this user's devices: clear the dot in place —
        // no fetch needed, the frame carries the whole change.
        if frame.type == "read", let tid = frame.thread_id, let at = frame.last_read_at {
            store.applyReadFrame(threadID: tid, lastReadAt: at)
            return
        }
        // A DM ended or revived (#578), by either side, maybe elsewhere —
        // fold the flag in place like presence; the frame is the change.
        if frame.type == "dm_closed" || frame.type == "dm_reopened",
           let tid = frame.thread_id {
            store.applyDMClosed(threadID: tid, closed: frame.type == "dm_closed")
            return
        }
        // The space thread was just created somewhere (content-free prod,
        // internal/messenger/spacethread.go) — fetch it and fold its installs.
        if frame.type == "space_thread" {
            Task { await store.reloadSpaceApps() }
            return
        }
        // The app set changed (a custom/member app deployed or updated,
        // anywhere): refresh the catalogue — through a command host,
        // minted if no page is alive to answer (an all-native session
        // may have none). An update or removal also refreshes every cached
        // app webview: a live page can't swap an app's code in place
        // (sandbox.js won't re-register a loaded id), so parked pages
        // reload invisibly and a visible one gets an inline reload offer
        // — without this a surface keeps running the old version until
        // its webview happens to be rebuilt. A brand-new app registers
        // live in-page, so "created" needs no reload.
        if frame.type == "apps_changed" {
            store.refreshAppCatalog()
            if frame.kind == "updated" || frame.kind == "removed" {
                AppWebViewCache.shared.handleAppsChanged(
                    instanceID: store.instance.id, kind: frame.kind ?? "updated")
            }
            return
        }
        // A member lacks the instance key (#1376): if we hold it, wrap it
        // to them — the holder side of the keyless self-heal, mirroring
        // the web (shell.js). Without this a native-only space never
        // grants, and the joiner stays "Someone" to everyone.
        if frame.type == "instance_key_nudge", let uid = frame.user_id {
            store.handleInstanceKeyNudge(userID: uid)
            return
        }
        // The space thread's own frames: fold installs in place — the
        // thread never appears in /api/threads, so a refresh would learn
        // nothing about it.
        if let tid = frame.thread_id, tid == store.spaceApps.threadID {
            store.spaceApps.handleLive(frame)
            return
        }
        // Any stored-message mutation anywhere in the instance refreshes
        // the sidebar (previews, ordering, unread) — debounced so a burst
        // is one refresh. role_changed rides the same path: an admin
        // promotion is server-synthesized, not a stored-message mutation,
        // but invalidates the same roster reportableAdmins and
        // isAdmin-gated UI read — without this a stale copy would
        // persist until the next msg/edit/delete.
        guard frame.ephemeral != true,
              (["msg", "edit", "delete", "role_changed", "pinned_changed", "thread_settings"] + LevelKeys.frames).contains(frame.type) else { return }
        if frame.type == "msg" { notifyIfBackgrounded(frame) }
        scheduleRefresh()
    }

    // Local notifications for the NATIVE surface — the webview used to post
    // these (chat.js decrypted + suppressed), but the takeover doesn't mount
    // it, so native mode had gone silent. Same suppressions: your own
    // messages, and everything while the app is frontmost (you're reading).
    private func notifyIfBackgrounded(_ frame: ChatSocket.Frame) {
        guard !NSApp.isActive,
              let tid = frame.thread_id, let blob = frame.blob,
              let thread = store.threads.first(where: { $0.id == tid }),
              !thread.isMuted
        else { return }
        let myUserId = store.myUserId
        let instanceID = instance.id
        let origin = instance.origin
        // The row this banner is about — a tap lands ON it, not merely in the
        // chat (the tap route's nativeJump). Never stamped for a reaction
        // below: a reaction event has no bubble of its own to land on.
        let messageID = frame.id ?? 0
        let labels = store.senderLabels
        let mutedPeople = store.mutedPeople
        // The AES open runs detached — this fires for every message on the
        // instance socket while backgrounded; posting the banner is
        // thread-safe.
        Task.detached(priority: .utility) {
            guard let key = try? GroupKey(base64url: thread.threadKeyB64),
                  let p = try? key.decryptJSON(MessagePayload.self, blob: blob),
                  p.uid != myUserId,
                  // A muted person never buzzes (#578) — their uid rides inside
                  // the ciphertext, so only this post-decrypt point can know.
                  // Local banners can drop outright where the iOS extension
                  // must ship a passive entry.
                  !(p.uid.map { mutedPeople.contains($0) } ?? false)
            else { return }
            // Senders resolve like the iOS extension: the name THIS member
            // shows for them (per-viewer names, #577), then the payload's
            // snapshot. nil = no real person to show (app/system events).
            let resolvedName: String? = {
                if let uid = p.uid, let named = labels[uid], !named.isEmpty { return named }
                if let n = p.name, !n.isEmpty { return n }
                return nil
            }()
            let sender = resolvedName ?? "Someone"
            let content = UNMutableNotificationContent()
            content.title = thread.title
            content.threadIdentifier = tid
            if p.isReactionEvent {
                // Reactions notify only the reacted-to message's author — and
                // the Mac posts local notifications, so unlike the iOS NSE it
                // can drop the rest outright. Un-reacts and reactions to
                // legacy uid-less messages notify no one.
                guard p.on == true, let target = p.targetUid, target == myUserId else { return }
                let emoji = p.emoji ?? ""
                content.body = thread.kind == "group"
                    ? "\(sender) reacted \(emoji) to your message"
                    : "Reacted \(emoji) to your message"
                content.sound = .default
                content.userInfo = ["instance": instanceID, "thread": tid]
                try? await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                return
            }
            // An APP EVENT banners only what a feed would say — the same
            // renderable() projection the iOS extension uses. A whiteboard
            // stroke or a todo re-order (state-only, no projection) stays
            // SILENT instead of buzzing "New message"; a projected event
            // speaks the app's own line ("added “buy milk”"), and apps
            // customise further via their events' notice field, which the
            // projections already read (remind.fire).
            var body = p
            var actorBaked = false
            if !p.isRenderableChat {
                guard let proj = ChatFeedModel.renderable(blob, key: key,
                                                          group: thread.kind == "group",
                                                          myUserId: myUserId)
                else { return }
                body = proj
                // Group action lines carry their actor in the text now
                // ("James added …") — prefixing the sender again would
                // stutter ("James James added …").
                actorBaked = thread.kind == "group" && proj.action == true
            }
            // The banner text mirrors the iOS extension exactly — and it must
            // never be empty: macOS re-lays-out a communication banner with no
            // body as "app name + sender", dropping the message entirely (a
            // textless app event rendered as the baffling "Eleven / James").
            var text = markdownPlainText(body.text ?? "")
            if text.isEmpty {
                let n = body.attachments?.count ?? 0
                text = n > 0 ? (n == 1 ? "📎 Attachment" : "📎 \(n) attachments") : "New message"
            }
            // An action line reads as one sentence ("Bob added “buy milk”");
            // in a DM the title already names the sender; groups prefix them.
            if body.action == true {
                content.body = actorBaked ? text : "\(sender) \(text)"
            } else {
                content.body = thread.kind == "group" ? "\(sender): \(text)" : text
            }
            content.sound = .default
            content.userInfo = ["instance": instanceID, "thread": tid]
            if messageID > 0 { content.userInfo["message"] = messageID }
            // Sender's face on the banner where possible — same restyle the
            // iOS extension applies (CommunicationNotification); a build
            // without the communication entitlement just keeps the banner.
            var deliver: UNNotificationContent = content
            if let name = resolvedName,
               let styled = CommunicationNotification.decorate(
                   content, senderName: name, senderUID: p.uid,
                   origin: origin, conversationID: tid,
                   groupName: thread.kind == "group" ? thread.title : nil,
                   messageText: text) {
                deliver = styled
            }
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: deliver, trigger: nil))
        }
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            Task {
                await self.store.refresh()
                // The chat that's open in front of you is being read — new
                // arrivals in it must not pile up an unread badge.
                if self.isActive, let id = self.lastThreadID,
                   let t = self.store.threads.first(where: { $0.id == id }), t.unread {
                    self.store.markRead(t)
                }
            }
        }
    }
}

// 🤖 A window's live spaces, keyed by origin (SavedInstance.id). Per window —
// MacAppState owns it — because that is exactly the ownership the panes had:
// each window kept its own store + socket per space it showed. A plain class,
// never published: creating or dropping a live object must not invalidate the
// views observing MacAppState.
@MainActor
final class MacSpaceLives {
    private var lives: [String: MacSpaceLive] = [:]

    nonisolated init() {}

    /// 🤖 The space's live object, created on first ask. The first record wins
    /// for the object's lifetime — the store the pane used to own behaved
    /// the same way (a @StateObject keeps its first value). Except once the space
    /// has turned its token away: then it can only fail, so a new one starts over.
    func live(for instance: SavedInstance) -> MacSpaceLive {
        if let l = lives[instance.id] {
            let had = l.instance.deviceToken
            guard had != instance.deviceToken, SpaceKeys.isRefused(had) else { return l }
            l.stop()
        }
        let l = MacSpaceLive(instance: instance)
        lives[instance.id] = l
        return l
    }

    /// 🤖 Tear down every space that's no longer saved here (removed, or dropped
    /// by a vault tombstone): its socket stops and its store goes.
    func retain(only ids: Set<String>) {
        for (id, l) in lives where !ids.contains(id) {
            l.stop()
            lives[id] = nil
        }
    }

    /// 🤖 The window is closing — stop every socket now rather than trusting the
    /// last reference to drop.
    func stopAll() {
        for l in lives.values { l.stop() }
        lives = [:]
    }
}

// 🤖 A space that turned this Mac away, given the key in the person's saved list.
extension MacAppState: SpaceHolder {
    func rekey(_ next: [SavedInstance]) {
        instances = next
        InstancesStore.save(next)
    }
}
