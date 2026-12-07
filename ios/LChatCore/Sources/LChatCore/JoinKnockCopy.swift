import Foundation

// 🤖 The open-join-link words for the iOS and Mac sheets, in one place so the
// platforms can't drift, and kept in step with the web's join page (join.html
// knock-tpl / waiting-tpl, knock.js, joinknock.js). Sentence case, no em
// dashes (the UI copy rules).
public enum JoinKnockCopy {
    /// Why a link can't take a request (the server's JoinLink.closedReason;
    /// anything unknown reads as closed). knock.js joinLinkClosedMessage.
    public static func closed(reason: String) -> String {
        switch reason {
        case "expired": return "This link has expired. Ask whoever shared it for a new one."
        case "full": return "This link has reached its limit. Ask whoever shared it for a new one."
        default: return "This link isn't taking requests right now. Ask whoever shared it for a new one."
        }
    }

    /// The form's heading: "Join Family" on an instant link, else
    /// "Ask to join Family".
    public static func title(mode: JoinKnockMode, spaceName: String) -> String {
        switch (mode, spaceName.isEmpty) {
        case (.auto, true): return "Join this space"
        case (.auto, false): return "Join \(spaceName)"
        case (_, true): return "Ask to join"
        case (_, false): return "Ask to join \(spaceName)"
        }
    }

    public static func body(mode: JoinKnockMode) -> String {
        switch mode {
        case .auto: return "Only members see your name. You can change it any time."
        case .ask: return "The admins will see your name and note, and let you in from there."
        case .full: return "The space is full right now, so an admin will let you in."
        }
    }

    /// Instant links take no note: there's no one to read it.
    public static func wantsNote(_ mode: JoinKnockMode) -> Bool { mode != .auto }

    public static let nameLabel = "Your name"
    public static let noteLabel = "A note for the admins (optional)"
    public static let notePrompt = "e.g. Sam from the running club"
    public static let nameLimit = 32
    public static let noteLimit = 280

    public static func send(mode: JoinKnockMode) -> String { mode == .auto ? "Join" : "Send request" }
    public static func sending(mode: JoinKnockMode) -> String { mode == .auto ? "Joining…" : "Sending…" }

    public static let waitingTitle = "Request sent"
    public static let waitingBody = "An admin will see your request soon. Keep this open to go straight in once you're approved, or come back to the app later."
    public static let waitingStatus = "Waiting for an admin…"
    public static let waitingOffline = "Can't reach the server. Still trying…"
    public static let declined = "Your request wasn't approved."
    public static let expired = "This request has expired. Open the link again to ask once more."

    public static let cantReach = "Couldn't reach the server. Try again."
    public static let busy = "Lots of requests right now. Try again in a little while."
    public static let didntGoThrough = "Your request didn't go through. Try again."
    public static let prepareFailed = "Something went wrong preparing your request. Try again."
}
