import Foundation
import Intents
import UserNotifications

// Re-presents a message banner as a system "communication notification" — the
// sender's face as the big icon with the app icon badged on its corner, like
// Messages/WhatsApp — by describing the message to iOS as an INSendMessageIntent
// and letting UNNotificationContent.updating(from:) restyle the content. Shared
// by the iOS notification extension (APNs path) and the Mac's local banners so
// the two platforms can't drift. Purely cosmetic + best-effort: any failure
// (no communication entitlement on this build, malformed image) returns nil and
// the caller ships the plain banner it already built.
public enum CommunicationNotification {
    /// The decorated content, or nil to keep the caller's plain banner.
    /// - senderUID keys the avatar lookup (SharedAvatarCache) and gives the
    ///   system a stable per-person identity; without one the sender still gets
    ///   named, just with a monogram circle.
    /// - groupName (a group chat's title) renders as the subtitle line; pass
    ///   nil for DMs, where the sender name alone is the title.
    /// - messageText is the plain body — no "Sender: " prefix; the intent
    ///   carries the sender, so a prefixed body would read twice.
    public static func decorate(_ content: UNNotificationContent,
                                senderName: String, senderUID: String?,
                                origin: String, conversationID: String,
                                groupName: String?, messageText: String) -> UNNotificationContent? {
        // The sender's cached photo, else the same initials-on-colour monogram
        // the app draws for them — never the system's gray silhouette.
        var image: INImage?
        if let uid = senderUID, let data = SharedAvatarCache.imageData(origin: origin, uid: uid) {
            image = INImage(imageData: data)
        } else if let data = MonogramImage.pngData(name: senderName) {
            image = INImage(imageData: data)
        }
        // The handle/customIdentifier scope the person to their instance —
        // the same uid on two instances is two different people.
        let handle = INPersonHandle(value: "\(origin)|\(senderUID ?? senderName)", type: .unknown)
        let sender = INPerson(personHandle: handle, nameComponents: nil,
                              displayName: senderName, image: image,
                              contactIdentifier: nil,
                              customIdentifier: handle.value)
        let intent = INSendMessageIntent(recipients: nil,
                                         outgoingMessageType: .outgoingMessageText,
                                         content: messageText,
                                         speakableGroupName: groupName.map { INSpeakableString(spokenPhrase: $0) },
                                         conversationIdentifier: conversationID,
                                         serviceName: nil,
                                         sender: sender,
                                         attachments: nil)
        // The donation is what feeds share-sheet/Siri people suggestions;
        // the visual restyle below works without it, so ignore failures.
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate(completion: nil)

        guard let mutable = content.mutableCopy() as? UNMutableNotificationContent else { return nil }
        // updating(from:) takes title/subtitle from the intent's sender/group;
        // the body stays ours, so strip any sender prefix down to the text.
        mutable.body = messageText
        return try? mutable.updating(from: intent)
    }
}
