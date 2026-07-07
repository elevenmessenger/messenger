import Foundation

// 🤖 The native side of the companion apps' Chat view: each mini-app event
// projects into a chat line exactly the way the app's own chatMessage() does
// on the web (apps/remind.js, apps/todo.js) — a bot bubble for something the
// app tells YOU, an action line for something you did. Only the companion
// apps (the ones implementing chatMessage) appear here; takeover apps have no
// chat view to project into.
public enum AppChatProjection {
    /// The event payload fields the projections read (decoded from the same
    /// decrypted blob as MessagePayload — apps emit richer objects).
    public struct AppEvent: Codable {
        public var type: String?
        public var text: String?
        public var when: Double?    // ms since epoch (remind.add)
        public var notice: Notice?
        public struct Notice: Codable { public var body: String? }
    }

    /// The start-of-history intro each companion app shows above its chat —
    /// apps/<id>.js chatIntro, verbatim.
    public static let intros: [String: String] = [
        "todo": "This is the start of your chat history with To-do. Type /todo Something to add a to-do — e.g. /todo buy milk. You can see, add, and check off to-dos in the Interface view.",
        "remind": "This is the start of your chat history with Reminders. Type /remind me in 10 minutes to Something — e.g. /remind me in 10 minutes to call mum. You can see and manage your reminders in the Interface view.",
    ]

    // Inline (not ThreadStore.personalApps): projections run off-main in the
    // detached history fold, and that catalog is main-actor state.
    public static func title(_ appID: String) -> String {
        ["todo": "To-do", "remind": "Reminders"][appID] ?? appID
    }

    /// Project one event into a chat line; nil = this event doesn't render
    /// (state-only events like todo.toggle, mirroring chatMessage's nulls).
    public static func project(_ e: AppEvent) -> (text: String, action: Bool, appID: String)? {
        switch e.type {
        case "remind.fire":
            return ("You asked me to remind you: “\(e.notice?.body ?? "")”", false, "remind")
        case "remind.add":
            let at = e.when.map(absTime) ?? ""
            return ("set a reminder: “\(e.text ?? "")”" + (at.isEmpty ? "" : " — " + at),
                    true, "remind")
        case "todo.add":
            return ("added “\(e.text ?? "")”", true, "todo")
        default:
            return nil
        }
    }

    // remind.js absTime: "Sat 4 Jul at 23:16".
    static func absTime(_ ms: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM 'at' HH:mm"
        return f.string(from: Date(timeIntervalSince1970: ms / 1000))
    }
}
