import Foundation

// Which decrypted pushes deserve a notification at all. The server can't
// decide: who reacted to whom, who this member muted, and whether an event says
// anything are all inside the ciphertext. So the iOS notification extension
// asks here, after decrypting, and drops the rest outright
// (com.apple.developer.usernotifications.filtering, LChatNSE.entitlements).
//
// Pure and in LChatCore because the extension itself has no test target.
public enum PushFilter {
    /// - Parameters:
    ///   - threadMuted: this member muted the chat (the flag parked with its key).
    ///   - mutedPeople: uids this member muted in the space.
    ///   - myUid: this member's uid there; nil on entries parked by old builds.
    public static func shouldNotify(_ payload: MessagePayload, threadMuted: Bool,
                                    mutedPeople: Set<String>, myUid: String?) -> Bool {
        if threadMuted { return false }
        if let uid = payload.uid, mutedPeople.contains(uid) { return false }
        // Nobody said anything: a reply chain moved into a thread.
        if payload.isThreadConvertEvent { return false }
        // A new reaction is news only to the author of the message it's on.
        // Un-reacts, and reactions to uid-less legacy messages, are news to no one.
        if payload.isReactionEvent {
            guard payload.on == true, let target = payload.targetUid else { return false }
            return target == myUid
        }
        return true
    }
}
