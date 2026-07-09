import Foundation

// 🤖 Native slash-command routing, mirroring the web (apps.js runCommand +
// apps/chat.js). The native feed can't run the mini-app JS or render the bot's
// action chips, so the client-answerable commands are handled DIRECTLY here —
// `/me` broadcasts an action line, `/theme`/`/themes` drive the native theme,
// and anything else is sent to the thread as-is so a bot answers it (the same
// fallthrough the web uses for bot-owned commands).
public enum SlashCommand: Equatable {
    case me(String)            // broadcast "<name> <action>" as an action line
    case setTheme(String)      // apply a native theme id
    case openThemes            // open the theme picker (unknown/blank /theme)
    case help                  // list available commands (private notice)
    case sendAsMessage         // not a client command — send the text as-is

    /// Classify composer text. `meName` is the sender's screen name (for /me).
    public static func parse(_ text: String, meName: String) -> SlashCommand {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "/" else { return .sendAsMessage }

        // /me waves → an action line (mirrors parseMeCommand). A bare /me sends
        // nothing meaningful; treat it as a normal (empty-ish) message.
        if let action = parseMe(trimmed) {
            return action.isEmpty ? .sendAsMessage : .me("\(meName) \(action)")
        }

        // First token → command name.
        let name = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? trimmed
        let args = trimmed.dropFirst(name.count).trimmingCharacters(in: .whitespaces)

        switch name.lowercased() {
        case "/theme":
            let id = themeID(for: args)
            return id.map(SlashCommand.setTheme) ?? .openThemes
        case "/themes":
            return .openThemes
        case "/help":
            return .help
        default:
            // Unknown or bot-owned (/dark, /light, /profile, …) → send it; a bot
            // answers where present, exactly like the web's bot-command path.
            return .sendAsMessage
        }
    }

    /// "/me waves" → "waves" (or "" for a bare /me); nil when it isn't a /me line.
    static func parseMe(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.lowercased() == "/me" || t.lowercased().hasPrefix("/me ") else { return nil }
        return String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
    }

    /// Map a /theme argument to a native theme id (ChatTheme.presets), tolerating
    /// "lit room" / "Lit Room" → "litroom". nil = unknown → open the picker.
    static func themeID(for arg: String) -> String? {
        let a = arg.lowercased().replacingOccurrences(of: " ", with: "")
        guard !a.isEmpty else { return nil }
        return ChatTheme.presets.first { $0.id == a }?.id
    }
}

// 🤖 Commands the native shell forwards to its per-thread COMMAND-HOST webview
// (the web command engine — shell.js installCommandHost) instead of handling
// natively or sending as a message. These are the web's panel-opening commands;
// only ones that act in the CURRENT thread (or need no thread at all) belong
// here — the embed page holds a single thread's key, so a command that routes
// to another thread (/todo) can't resolve there. Keep name + desc matching the
// web app's declaration (apps/emoji.js), like the botCommands mirror in
// ComposerTypeahead.swift.
public enum WebPanelCommands {
    public static let catalog: [(name: String, desc: String)] = [
        ("/emoji", "browse emoji — tap one to add it to your message"),
        // /gif moved to web/static/apps-disabled (an install-it-yourself
        // reference, not a default) — forwarding commands that only exist
        // when an admin has INSTALLED an app needs a dynamic catalog, an
        // open follow-up. Until then only always-present commands live here.
    ]

    /// Whether composer text names a command the command host answers —
    /// matched on the first token, case-insensitively, like SlashCommand.parse.
    public static func owns(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.first == "/" else { return false }
        let name = t.split(separator: " ", maxSplits: 1).first.map(String.init) ?? t
        return catalog.contains { $0.name == name.lowercased() }
    }
}
