import Foundation

// @mentions in message text — the render-layer scan (the twin of the web's
// renderRichText plain hook in apps/chat.js). A mention is plain text on the
// wire: "@" + the person's PUBLISHED label, so every member can resolve it
// against their own decrypted roster; nothing here touches the markdown tree
// or the payload (vector `mention_is_render_layer` pins that). Matching is on
// published labels; only what THIS viewer sees on the chip is their name for
// the person (#577).
public struct MentionIndex: Hashable {
    public struct Entry: Hashable {
        /// The published name mentions travel as — the match key.
        public let label: String
        public let uid: String
        /// What this viewer shows on the chip (their nickname when set).
        public let display: String
        /// False for yourself — a self-mention stays a plain bold chip.
        public let tappable: Bool
        public init(label: String, uid: String, display: String, tappable: Bool) {
            self.label = label
            self.uid = uid
            self.display = display
            self.tappable = tappable
        }
    }

    /// Longest label first, so "@Ada Lovelace" wins over a member named "Ada"
    /// (the web sorts its alternation the same way).
    let entries: [Entry]
    /// Cheap cache-buster: bubbles bake mention runs into memoised
    /// AttributedStrings, so a roster/nickname change must miss the memo —
    /// the web's repaintMentionsOf problem, solved at the key.
    public let rev: Int

    public init(entries: [Entry]) {
        self.entries = entries
            .filter { !$0.label.isEmpty && !$0.uid.isEmpty }
            .sorted { $0.label.count > $1.label.count }
        var h = Hasher()
        h.combine(self.entries)
        self.rev = h.finalize()
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// Fast pre-check so plain messages keep their no-AttributedString fast
    /// paths: only text containing "@" can hold a mention.
    public func mayMention(_ s: String) -> Bool {
        !entries.isEmpty && s.utf8.contains(UInt8(ascii: "@"))
    }

    public enum Segment: Equatable {
        case text(String)
        case mention(Entry)
    }

    /// Split one plain text run into text + mention segments, by the web's
    /// exact rules (chat.js renderRichText): the "@" must not sit mid-word or
    /// in an email (previous char not [A-Za-z0-9_@.]), the longest published
    /// label at that spot wins, and the label must not be followed by a word
    /// char — so "@Ada," mentions Ada but "user@Ada.com" mentions no one.
    public func split(_ s: String) -> [Segment] {
        guard mayMention(s) else { return s.isEmpty ? [] : [.text(s)] }
        var out: [Segment] = []
        var plainStart = s.startIndex
        var i = s.startIndex
        var prev: Character?
        while i < s.endIndex {
            if s[i] == "@", prev.map(Self.blocksMentionStart) != true,
               let entry = match(at: s.index(after: i), in: s) {
                if plainStart < i { out.append(.text(String(s[plainStart..<i]))) }
                out.append(.mention(entry))
                i = s.index(s.index(after: i), offsetBy: entry.label.count)
                plainStart = i
                prev = "@" // any char that blocks a directly-adjacent "@" run
                continue
            }
            prev = s[i]
            i = s.index(after: i)
        }
        if plainStart < s.endIndex { out.append(.text(String(s[plainStart...]))) }
        return out
    }

    private func match(at start: String.Index, in s: String) -> Entry? {
        for e in entries where s[start...].hasPrefix(e.label) {
            let end = s.index(start, offsetBy: e.label.count)
            if end == s.endIndex || !Self.isWordChar(s[end]) { return e }
        }
        return nil
    }

    // JS \w — ASCII letters, digits, underscore (the web regex has no /u).
    private static func isWordChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "_")
    }

    // The web's prevCh guard: /[\w@.]/ — mid-word and email domains never
    // start a mention.
    private static func blocksMentionStart(_ c: Character) -> Bool {
        isWordChar(c) || c == "@" || c == "."
    }
}

// The tappable chip's URL — an app-internal scheme the feed containers
// intercept with an OpenURLAction (AttributedString's .link is the one way a
// run inside a wrapping Text can be tapped). Never registered with the OS;
// it exists only between buildInline and the feed's handler.
public enum MentionLink {
    public static let scheme = "lchat-mention"

    public static func url(uid: String) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = ""
        c.path = "/" + uid // URLComponents percent-encodes what needs it
        return c.url
    }

    /// The uid a mention tap carries, nil for any other URL.
    public static func uid(from url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        // URL.path is already percent-DEcoded — no second decode.
        let uid = String(url.path.drop(while: { $0 == "/" }))
        return uid.isEmpty ? nil : uid
    }
}
