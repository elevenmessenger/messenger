import Foundation

// 🤖 The native mirror of the web's default-command rule (apps.js
// defaultCommandFor + each app's `defaultCommand`/`composerPlaceholder` in
// web/static/apps/*.js): in a personal app-thread with NO bot member, plain
// composer text runs the app's default command instead of sending a chat
// message nobody reads — typing "buy milk" into To-do just adds it. With a bot
// present the rule steps aside (plain text is a real message for the LLM), and
// slash text never falls through — a leading "/" always means command.
public enum AppDefaultCommand {
    public struct Spec: Equatable {
        public let eventType: String    // the app event plain text emits ("todo.add")
        public let command: String      // the local verb it sugar-coats ("/add")
        public let placeholder: String  // the composer's advertisement of the routing
    }

    // One entry per app that declares a defaultCommand on the web — keep in
    // sync with web/static/apps/*.js (like AppChatProjection's tables).
    static let specs: [String: Spec] = [
        "todo": Spec(eventType: "todo.add", command: "/add", placeholder: "Add a to-do…"),
    ]

    /// The default-command spec for a thread, or nil when the rule is off:
    /// not an app-thread, no default declared, or a bot member present.
    public static func spec(appID: String?, hasBot: Bool) -> Spec? {
        guard let appID, !hasBot else { return nil }
        return specs[appID]
    }

    /// The event text a composer draft should emit under `spec`, or nil to send
    /// the draft as a normal message. Plain text routes wholesale; the app's own
    /// local verb ("/add buy milk") routes with the verb stripped; any other
    /// slash text is left alone (a "/" always means command, never content).
    public static func route(_ text: String, spec: Spec) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first != "/" { return trimmed }
        if trimmed.lowercased() == spec.command { return nil } // bare verb — nothing to add
        if trimmed.lowercased().hasPrefix(spec.command + " ") {
            let args = trimmed.dropFirst(spec.command.count).trimmingCharacters(in: .whitespaces)
            return args.isEmpty ? nil : args
        }
        return nil
    }
}
