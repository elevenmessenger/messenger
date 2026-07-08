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
        // The verbs that add IN this thread, verb-stripped: the local command
        // first ("/add" — the drift gate pins it to todo.js defaultCommand),
        // then the app's global alias ("/todo"), which the web also runs here.
        public let verbs: [String]
        public let placeholder: String  // the composer's advertisement of the routing
        public let desc: String         // the local verb's typeahead one-liner ("Add a to-do")
        // The bare-verb push-back, shown inline like the web's in-thread usage
        // reply — a bare "/add" or "/remind" must get feedback, never silence.
        public let usage: String
    }

    // One entry per app that declares a defaultCommand on the web — keep in
    // sync with web/static/apps/*.js (like AppChatProjection's tables).
    // Reminders' verb list is just its global /remind: the web made the global
    // the default (its "what + when" IS the in-thread grammar), so there's no
    // local twin to lead with.
    static let specs: [String: Spec] = [
        "todo": Spec(eventType: "todo.add", verbs: ["/add", "/todo"],
                     placeholder: "Add a to-do…", desc: "Add a to-do",
                     usage: "Usage: /add <task> — e.g. /add buy milk"),
        "remind": Spec(eventType: "remind.add", verbs: ["/remind"],
                       placeholder: "Remind me… e.g. call mum in 2h", desc: "Set a reminder",
                       usage: remindWhenPrompt),
    ]

    // remind.js's "when?" push-back, shown when routed text has no parseable
    // time — the same wording as the web's usage reply.
    public static let remindWhenPrompt =
        "When should I remind you? Try “call mum in 10 minutes”, “standup at 9:00”, or “renew passport | 2026-08-01”."

    /// The default-command spec for a thread, or nil when the rule is off:
    /// not an app-thread, no default declared, or a bot member present.
    public static func spec(appID: String?, hasBot: Bool) -> Spec? {
        guard let appID, !hasBot else { return nil }
        return specs[appID]
    }

    /// The app-local commands the "/" typeahead lists inside `appID`'s own
    /// thread — the native slice of the web's commandCatalog(threadId), where
    /// local verbs lead and the app's global alias drops out as redundant.
    /// Unlike spec(), NOT bot-gated: the verb works in the thread either way.
    public static func localCommands(appID: String?) -> [(name: String, desc: String)] {
        guard let appID, let spec = specs[appID], let verb = spec.verbs.first else { return [] }
        return [(name: verb, desc: spec.desc)]
    }

    /// What the composer should do with a draft in a default-command thread.
    public enum Routing: Equatable {
        case event(String) // emit the app event carrying this text
        // Consumed with nothing to emit (a bare verb): the caller keeps the
        // draft and sends NOTHING — the native stand-in for the web's private
        // usage reply, and never a dead chat bubble.
        case swallow
        case passthrough   // not ours — the normal send path decides
    }

    /// Classify a draft. Plain text routes wholesale; one of the app's verbs
    /// ("/add buy milk", or the global "/todo buy milk" exactly as the web runs
    /// it in-thread) routes with the verb stripped; a bare verb is swallowed;
    /// any other slash text passes through (a "/" always means command).
    public static func routing(_ text: String, spec: Spec) -> Routing {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .passthrough }
        if trimmed.first != "/" { return .event(trimmed) }
        let lower = trimmed.lowercased()
        for verb in spec.verbs {
            if lower == verb { return .swallow } // bare verb — nothing to add
            if lower.hasPrefix(verb + " ") {
                let args = trimmed.dropFirst(verb.count).trimmingCharacters(in: .whitespaces)
                return args.isEmpty ? .swallow : .event(args)
            }
        }
        return .passthrough
    }
}

extension ChatFeedModel {
    /// The composer-facing outcome of routing a draft through a thread's
    /// default command — the ONE shared entry point both native composers call
    /// (NativeChatScreen on iOS, NativeFeedView on the Mac), so the platforms
    /// can't drift on the contract.
    public enum DefaultCommandOutcome: Equatable {
        case sent             // event emitted — clear the draft
        case kept             // consumed, nothing sent (bare verb, or a down socket) — keep the draft
        case rejected(String) // consumed with a push-back to SHOW ("when should I remind you?") — keep the draft
        case notHandled       // not ours — continue to the normal send path
    }

    /// Async because Reminders schedules its fire on the server before
    /// emitting (remind.js addReminder's order); To-do resolves immediately.
    public func routeDefaultCommand(_ draft: String, spec: AppDefaultCommand.Spec) async -> DefaultCommandOutcome {
        switch AppDefaultCommand.routing(draft, spec: spec) {
        case .passthrough: return .notHandled
        case .swallow:
            // A bare verb gets the usage line, like the web's in-thread reply
            // — silence would leave the platforms answering the same keystroke
            // differently.
            return .rejected(spec.usage)
        case .event(let text):
            if spec.eventType == "remind.add" {
                // Timeless text is the app pushing back, not an error path —
                // the composer shows the prompt and keeps the draft for fixing.
                guard let p = ReminderParse.parse(text) else {
                    return .rejected(AppDefaultCommand.remindWhenPrompt)
                }
                return await addReminder(text: p.text, when: p.when) ? .sent : .kept
            }
            return sendAppEvent(type: spec.eventType, text: text) ? .sent : .kept
        }
    }
}
