import LChatCore
import UserNotifications

// The E2EE half of push: the APNs payload carries only the ciphertext blob and
// thread id (internal/messenger/apns.go) — this extension decrypts it ON DEVICE with the thread key
// the app parked in the shared keychain (SharedThreadKeys) and rewrites the
// placeholder "New message" banner into the real sender + text. If anything is
// missing (no key yet, undecryptable, dev build without the shared keychain
// entitlement) the placeholder ships as-is — never an error, never plaintext
// leaving the device.
//
// Since the decrypt happens here anyway, the message is also FILED into the
// shared local store (MessageStore, App Group container) at delivery time —
// so when the banner is tapped, the chat renders the message from disk
// instantly instead of waiting on a network round-trip. Best-effort like the
// banner itself: a store failure never blocks the notification.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var bestEffort: UNNotificationContent?

    // One-shot: the store-ingest Task and the expiry callback can race; the
    // banner must ship exactly once.
    private let shipLock = NSLock()
    private var shipped = false
    private func ship(_ content: UNNotificationContent) {
        shipLock.lock()
        let already = shipped
        shipped = true
        shipLock.unlock()
        if !already { handler?(content) }
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        bestEffort = content

        let info = request.content.userInfo
        guard let thread = info["thread"] as? String,
              let blob = info["blob"] as? String,
              let entry = SharedThreadKeys.lookup(threadID: thread)
        else {
            ship(content)
            return
        }

        // Stamp the owning space onto the delivered banner: the tap route
        // reads it before anything else (NotificationRoute .stamped), so
        // routing survives the park being evicted between delivery and tap.
        // On-device only — userInfo never travels anywhere.
        content.userInfo["origin"] = entry.origin

        guard let key = try? GroupKey(rawKey: entry.key),
              let payload = try? key.decryptJSON(MessagePayload.self, blob: blob)
        else {
            ship(content)
            return
        }

        // The row this push is about: needed by the store ingest on both paths
        // and by the tap's landing stamp. Older servers/relays send no id,
        // which simply means no target and nothing to file.
        let rowID = (info["id"] as? NSNumber)?.int64Value ?? 0
        let rowAt = (info["at"] as? NSNumber)?.int64Value ?? 0

        // Muted chats and people, reactions to someone else's message, thread
        // conversions: drop the push entirely. An empty content is how an
        // extension holding Apple's filtering entitlement
        // (com.apple.developer.usernotifications.filtering) says "show
        // nothing"; WITHOUT it iOS shows the original "New message" instead,
        // so the two must ship together. bestEffort goes empty too, or running
        // out of time while filing would resurrect the placeholder.
        guard PushFilter.shouldNotify(payload, threadMuted: entry.muted ?? false,
                                      mutedPeople: SharedMutedPeople.lookup(origin: entry.origin),
                                      myUid: entry.myUid) else {
            let nothing = UNNotificationContent()
            bestEffort = nothing
            // Dropped is not lost: still file what the feed folds, so a muted
            // chat opens caught up and a converted chain opens already tucked
            // into its thread.
            let row = payload.isThreadConvertEvent ? payload
                : rowID > 0 ? ChatFeedModel.renderable(blob, key: key, group: entry.group) : nil
            file(row, id: rowID, at: rowAt, entry: entry, thread: thread, thenShip: nothing)
            return
        }

        // Senders resolve through the parked member-name map — the name THIS
        // member shows for them (per-viewer names, #577) — falling back to
        // the payload's snapshot for older entries.
        let senderName = { (uid: String?, fallback: String?) -> String? in
            if let uid, let named = entry.names?[uid], !named.isEmpty { return named }
            return fallback
        }

        if payload.isReactionEvent {
            let sender = senderName(payload.uid, payload.name) ?? "Someone"
            let emoji = payload.emoji ?? ""
            content.title = entry.title
            content.threadIdentifier = thread
            // Only the reacted-to message's author gets this far (PushFilter).
            // In a DM the title already names the reactor; groups prefix them.
            content.body = entry.group
                ? "\(sender) reacted \(emoji) to your message"
                : "Reacted \(emoji) to your message"
            ship(content)
            return
        }

        let sender = senderName(payload.uid, payload.name) ?? "Someone"
        // Plain projection, not raw text — a notification body shows the
        // composer's opt-out escapes and markdown marks otherwise (same rule
        // as the sidebar previews).
        var text = markdownPlainText(payload.text ?? "")
        if text.isEmpty {
            let n = payload.attachments?.count ?? 0
            text = n > 0 ? (n == 1 ? "📎 Attachment" : "📎 \(n) attachments") : "New message"
        }
        content.title = entry.title
        // In a DM the title already names the sender; groups prefix them.
        content.body = entry.group ? "\(sender): \(text)" : text
        content.threadIdentifier = thread

        // Resolved BEFORE the restyle below because the tap's landing stamp has
        // to ride the content the restyle copies from. `renderable` also rules
        // out state-only app events; nil means no row to land on or file.
        let stored = rowID > 0 ? ChatFeedModel.renderable(blob, key: key, group: entry.group) : nil
        // Stamp the message beside the origin, for the same delivery-time-truth
        // reason: only here is the banner known to be about a real feed row, so
        // the tap can land on THAT message instead of merely opening the chat
        // (PushManager → routeNotificationTap → NativeChatScreen.pendingJump).
        // Reaction pushes returned above and are deliberately never stamped —
        // a reaction event has no bubble of its own to land on.
        if stored != nil { content.userInfo["message"] = rowID }

        // Restyle as a communication notification — the sender's photo (parked
        // in SharedAvatarCache by the app) as the banner icon, the app icon
        // badged on its corner. Only a real person-to-person message (named
        // sender) qualifies; app/system events keep the plain banner, as does
        // anything the restyle can't handle (no entitlement, no cached photo →
        // monogram is still applied by the system).
        var deliver: UNNotificationContent = content
        if let name = senderName(payload.uid, payload.name), !name.isEmpty,
           let styled = CommunicationNotification.decorate(
               content, senderName: name, senderUID: payload.uid,
               origin: entry.origin, conversationID: thread,
               groupName: entry.group ? entry.title : nil, messageText: text) {
            deliver = styled
            bestEffort = styled
        }

        // Ingest into the shared store when the payload carries the message's
        // server id (older servers/relays don't — the banner still works, the
        // app just fetches on open as before). Stored via the same projection
        // the feed folds (renderable), so app events land as their chat lines.
        file(stored, id: rowID, at: rowAt, entry: entry, thread: thread, thenShip: deliver)
    }

    /// File a row into the shared store, then hand over `content`. Ships
    /// straight away when there is nothing to file.
    private func file(_ row: MessagePayload?, id: Int64, at: Int64,
                      entry: SharedThreadKeys.Entry, thread: String,
                      thenShip content: UNNotificationContent) {
        guard let row, id > 0, at > 0 else {
            ship(content)
            return
        }
        Task {
            // A reused NSE process is still gated from the previous push's
            // close (MessageStore.suspend) — every ingest opens its own bracket.
            await MessageStore.shared.resume()
            await MessageStore.shared.upsert(
                instance: entry.origin, thread: thread,
                [.init(id: id, at: at, edited: false, reactions: [], payload: row)])
            // Drop the connection before shipping: this process suspends the
            // moment the banner is handed over, and an app-group sqlite lock
            // held across suspension is the 0xdead10cc kill — for the NSE
            // itself, and (via the 3s busy_timeout the app then waits out)
            // for the suspending app blocked behind it.
            await MessageStore.shared.suspend()
            ship(content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let bestEffort { ship(bestEffort) }
    }
}
