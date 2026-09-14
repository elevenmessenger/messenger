import Foundation

// The composer typeahead brain — the native mirror of the web's three pieces:
// ui.js composerToken (which token is the caret in), shell.js typeaheadItems
// (candidate ranking, identical cutoffs), and emoji.js (the curated shortcode
// map + emojiMatches + send-time emojify). iOS currently asks the embedded
// chat.js for this over the bridge (window.lchatNative.typeahead); this port
// lets both platforms rank natively and identically. Drift gates: the tests
// PARSE web/static/emoji.js and bot-commands.js from the repo and compare maps.

public enum ComposerTokenKind: Equatable { case command, emoji, mention }

public struct ComposerToken: Equatable {
    public let kind: ComposerTokenKind
    public let query: String
    public let start: Int // Character offset of the trigger — where a pick splices from
}

// ui.js TOKEN_CHAR: [a-z0-9_+-]i
private func isTokenChar(_ ch: Character) -> Bool {
    ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "+" || ch == "-")
}

/// ui.js composerToken: the typeahead-worthy token the caret sits in, or nil.
/// `/command` only at the start of the message (caret within the name);
/// `:emoji` needs a non-empty query (a bare ":" is punctuation); both `@` and
/// `:` triggers must follow whitespace or start-of-text.
public func composerToken(_ text: String, caret caretIn: Int? = nil) -> ComposerToken? {
    let chars = Array(text)
    let caret = min(caretIn ?? chars.count, chars.count)
    if chars.first == "/" {
        let nameEnd = chars.firstIndex(of: " ") ?? chars.count
        // max(1, …): caret 0 (before the slash) must yield an empty query like
        // the web's slice(1, 0), not an invalid range that traps.
        return caret <= nameEnd
            ? ComposerToken(kind: .command, query: String(chars[1..<max(1, caret)]), start: 0)
            : nil // caret past the name → args, no menu
    }
    var i = caret
    while i > 0, isTokenChar(chars[i - 1]) { i -= 1 }
    guard i > 0 else { return nil }
    let trigger = chars[i - 1]
    guard trigger == "@" || trigger == ":" else { return nil }
    if i >= 2, !chars[i - 2].isWhitespace { return nil } // mid-word trigger → not a token
    let query = String(chars[i..<caret])
    if trigger == ":" {
        guard !query.isEmpty else { return nil }
        return ComposerToken(kind: .emoji, query: query, start: i - 1)
    }
    return ComposerToken(kind: .mention, query: query, start: i - 1)
}

// ---- candidates (shell.js typeaheadItems) --------------------------------

public enum TypeaheadItem: Equatable, Identifiable {
    case command(name: String, desc: String)
    case emoji(glyph: String, code: String)
    // `name` is the PUBLISHED name — what the mention inserts, since every
    // member must resolve it; `display` is the name THIS member shows for the
    // person (per-viewer names, #577) — what the row renders.
    case mention(name: String, userId: String, display: String)

    /// What a pick splices into the draft, replacing token.start…caret.
    public var insert: String {
        switch self {
        case .command(let name, _): return name + " "
        case .emoji(let glyph, _): return glyph
        case .mention(let name, _, _): return "@" + name + " "
        }
    }

    public var id: String {
        switch self {
        case .command(let name, _): return "c|" + name
        case .emoji(_, let code): return "e|" + code
        case .mention(_, let userId, _): return "m|" + userId
        }
    }
}

/// shell.js typeaheadItems: candidates for a token, ranked identically to the
/// web (top 8; commands prefix-matched and bot-gated; mentions substring-matched
/// against the roster minus yourself). The command catalog is `appCommands` —
/// the thread's app-local verbs (web commandCatalog(threadId): they lead the
/// list, bot or no bot; see AppDefaultCommand.localCommands) — then
/// BOT_COMMANDS, which need a bot in the thread to answer them. The rest of the
/// web's client-owned commands (/todo, /remind, /help…) still come with the app
/// layer.
public func typeaheadItems(_ token: ComposerToken, roster: [RosterEntry],
                           myUserId: String, hasBot: Bool,
                           appCommands: [(name: String, desc: String)] = [],
                           displayNames: [String: String] = [:],
                           rows: [CommandRow] = []) -> [TypeaheadItem] {
    switch token.kind {
    case .command:
        let q = token.query.lowercased()
        // With a thread's live commandItems() rows (the command host reported
        // them — docs/native-apps.md phase 3), the web's own per-thread
        // catalogue drives the menu: every registered app's commands,
        // place-stamped and ranked by the framework. Bot-answered rows still
        // gate on a bot being present; /integrity (native-only, absent from
        // the web catalogue) rides along. Without rows — booting host, older
        // server — the hard-coded floor below stands, exactly as before.
        if !rows.isEmpty {
            let live = rows
                .filter { !($0.bot ?? false) || hasBot }
                .map { (name: $0.name, desc: $0.desc ?? "") }
                + [integrityCommand]
            var seenLive = Set<String>()
            return live
                .filter { $0.name.dropFirst().lowercased().hasPrefix(q) }
                .filter { cmd in
                    let key = cmd.name.lowercased()
                    guard !seenLive.contains(key) else { return false }
                    seenLive.insert(key)
                    return true
                }
                .prefix(8)
                .map { .command(name: $0.name, desc: $0.desc) }
        }
        // The web's rule (shell.js typeaheadItems): bot-answered commands show
        // only where a bot can answer them; client-answered ones show in every
        // thread — a botless DM still offers what the client itself runs. The
        // native split differs from the web's own: here the CLIENT answers
        // theming and /me (SlashCommands.swift) while /help falls through to a
        // bot — the web's mirror image — so each side ungates exactly what it
        // can answer itself.
        // Ordered like the web's commandCatalog: app verbs lead (appCommands,
        // below), then the panel commands, then /me, then the bot floor — so
        // the 8-item cap can only ever hide the TAIL of the bot list (the
        // web's cap victim is /profile too), never /me, which the previous
        // append-last ordering silently dropped in every botful thread.
        let floor = WebPanelCommands.catalog + [meCommand, integrityCommand]
            + botCommands.filter { hasBot || clientAnswered.contains($0.name) }
        // Deduplicate by name (case-insensitive) to avoid showing the same command twice
        var seen = Set<String>()
        return (appCommands + floor)
            .filter { $0.name.dropFirst().lowercased().hasPrefix(q) }
            .filter { cmd in
                let key = cmd.name.lowercased()
                guard !seen.contains(key) else { return false }
                seen.insert(key)
                return true
            }
            .prefix(8)
            .map { .command(name: $0.name, desc: $0.desc) }
    case .emoji:
        return emojiMatches(token.query, limit: 8)
            .map { .emoji(glyph: $0.emoji, code: $0.code) }
    case .mention:
        let q = token.query.lowercased()
        return roster
            // NB: JS `includes("")` is true but Swift `contains("")` is false —
            // an empty query must list everyone, like the web. Typing the name
            // YOU call someone finds them too (#577, the web's rosterMatches);
            // what inserts stays the published @name every member can resolve.
            .filter { $0.user_id != myUserId && !$0.label.isEmpty
                && (q.isEmpty || $0.label.lowercased().contains(q)
                    || (displayNames[$0.user_id]?.lowercased().contains(q) ?? false)) }
            .prefix(8)
            .map { e -> TypeaheadItem in
                let shown = displayNames[e.user_id] ?? ""
                return .mention(name: e.label, userId: e.user_id,
                                display: shown.isEmpty ? e.label : shown)
            }
    }
}

// bot-commands.js BOT_COMMANDS — Eleven's built-in floor, same order.
public let botCommands: [(name: String, desc: String)] = [
    ("/help", "what I can do"),
    ("/theme", "switch colour theme, e.g. /theme lagoon"),
    ("/themes", "browse the theme picker"),
    ("/dark", "switch to dark mode"),
    ("/light", "switch to light mode"),
    ("/profile", "edit your screen name & photo"),
]

// The subset of the floor the NATIVE client answers itself (SlashCommands.swift
// routes them locally) — offered in every thread, bot or no bot. /help, /dark,
// /light and /profile still fall through to a bot, so they stay gated.
let clientAnswered: Set<String> = ["/theme", "/themes"]

// /me is handled by the composer itself (SlashCommand.parseMe) — listed so the
// "/" typeahead surfaces it everywhere, like the web's commandCatalog does.
let meCommand = (name: "/me", desc: "post an action line, e.g. /me waves")

// /integrity is client-answered (SlashCommands.swift → the private report),
// per-instance, so it's offered in every thread like /me — the native twin of
// the web's registerFloorCommand("/integrity") entry (shell.js).
let integrityCommand = (name: "/integrity", desc: "check this space's tamper-evidence (only you see it)")

// ---- emoji (emoji.js) -----------------------------------------------------

/// emoji.js emojiMatches: prefix hits first, then substring; shorter names win
/// ties; aliases resolving to the same glyph de-duped keeping the first.
public func emojiMatches(_ query: String, limit: Int = 8, skinTone: EmojiSkinTone = .preferred) -> [(code: String, emoji: String)] {
    let q = query.lowercased()
    guard !q.isEmpty else { return [] }
    let names = EMOJI.keys.filter { $0.contains(q) }.sorted { a, b in
        let ap = a.hasPrefix(q) ? 0 : 1
        let bp = b.hasPrefix(q) ? 0 : 1
        if ap != bp { return ap < bp }
        if a.count != b.count { return a.count < b.count }
        return a < b
    }
    var out: [(String, String)] = []
    var seen = Set<String>()
    for code in names {
        let glyph = skinTone.applying(to: EMOJI[code]!)
        if seen.contains(glyph) { continue }
        seen.insert(glyph)
        out.append((code, glyph))
        if out.count >= limit { break }
    }
    return out
}

private let shortcodeRE = try! NSRegularExpression(pattern: ":([a-z0-9_+-]+):", options: [.caseInsensitive])

/// emoji.js emojify: replace known :shortcodes: with their emoji on send, so
/// the encrypted message stores the real glyph. Unknown names (and 10:30-style
/// text) pass through untouched.
public func emojify(_ text: String, skinTone: EmojiSkinTone = .preferred) -> String {
    let str = text as NSString
    var out = ""
    var last = 0
    for m in shortcodeRE.matches(in: text, range: NSRange(location: 0, length: str.length)) {
        let name = str.substring(with: m.range(at: 1)).lowercased()
        out += str.substring(with: NSRange(location: last, length: m.range.location - last))
        out += EMOJI[name].map { skinTone.applying(to: $0) } ?? str.substring(with: m.range)
        last = m.range.location + m.range.length
    }
    out += str.substring(from: last)
    return out
}

// emoji.js EMOJI — the curated shortcode map, transcribed verbatim. The drift
// gate (ComposerTypeaheadTests) parses emoji.js from the repo and compares
// every entry in both directions, so this can't silently diverge.
public let EMOJI: [String: String] = [
    // smileys & emotion
    "grinning": "😀", "smiley": "😃", "smile": "😄", "grin": "😁", "laughing": "😆", "satisfied": "😆",
    "sweat_smile": "😅", "rofl": "🤣", "joy": "😂", "slightly_smiling_face": "🙂", "upside_down_face": "🙃",
    "wink": "😉", "blush": "😊", "innocent": "😇", "heart_eyes": "😍", "star_struck": "🤩", "kissing_heart": "😘",
    "yum": "😋", "stuck_out_tongue": "😛", "stuck_out_tongue_winking_eye": "😜", "zany_face": "🤪",
    "money_mouth_face": "🤑", "hugs": "🤗", "thinking": "🤔", "shushing_face": "🤫", "zipper_mouth_face": "🤐",
    "neutral_face": "😐", "expressionless": "😑", "no_mouth": "😶", "smirk": "😏", "unamused": "😒",
    "roll_eyes": "🙄", "grimacing": "😬", "lying_face": "🤥", "relieved": "😌", "pensive": "😔", "sleepy": "😪",
    "sleeping": "😴", "mask": "😷", "face_with_thermometer": "🤒", "nauseated_face": "🤢", "vomiting": "🤮",
    "sneezing_face": "🤧", "hot_face": "🥵", "cold_face": "🥶", "woozy_face": "🥴", "dizzy_face": "😵",
    "exploding_head": "🤯", "cowboy_hat_face": "🤠", "partying_face": "🥳", "sunglasses": "😎", "nerd_face": "🤓",
    "confused": "😕", "worried": "😟", "frowning_face": "🙁", "open_mouth": "😮", "hushed": "😯", "astonished": "😲",
    "flushed": "😳", "pleading_face": "🥺", "cry": "😢", "sob": "😭", "scream": "😱", "confounded": "😖",
    "persevere": "😣", "disappointed": "😞", "sweat": "😓", "weary": "😩", "tired_face": "😫", "yawning_face": "🥱",
    "triumph": "😤", "rage": "😡", "angry": "😠", "cursing_face": "🤬", "smiling_imp": "😈", "imp": "👿",
    "skull": "💀", "poop": "💩", "hankey": "💩", "clown_face": "🤡", "ghost": "👻", "alien": "👽", "robot": "🤖",
    // hearts & symbols
    "heart": "❤️", "orange_heart": "🧡", "yellow_heart": "💛", "green_heart": "💚", "blue_heart": "💙",
    "purple_heart": "💜", "black_heart": "🖤", "broken_heart": "💔", "two_hearts": "💕", "sparkling_heart": "💖",
    "heartbeat": "💓", "heartpulse": "💗", "cupid": "💘", "gift_heart": "💝", "100": "💯", "anger": "💢",
    "boom": "💥", "collision": "💥", "sweat_drops": "💦", "dash": "💨", "zzz": "💤", "fire": "🔥", "star": "⭐",
    "star2": "🌟", "sparkles": "✨", "dizzy": "💫", "tada": "🎉", "confetti_ball": "🎊", "balloon": "🎈",
    "gift": "🎁", "white_check_mark": "✅", "heavy_check_mark": "✔️", "x": "❌", "warning": "⚠️", "question": "❓",
    "exclamation": "❗", "bell": "🔔", "crown": "👑", "gem": "💎", "lock": "🔒", "key": "🔑", "bulb": "💡",
    // hands & people
    "+1": "👍", "thumbsup": "👍", "-1": "👎", "thumbsdown": "👎", "ok_hand": "👌", "punch": "👊", "fist": "✊",
    "wave": "👋", "raised_hands": "🙌", "clap": "👏", "pray": "🙏", "muscle": "💪", "point_up": "☝️",
    "point_down": "👇", "point_left": "👈", "point_right": "👉", "v": "✌️", "crossed_fingers": "🤞",
    "handshake": "🤝", "writing_hand": "✍️", "eyes": "👀", "brain": "🧠", "baby": "👶",
    "shrug": "🤷", "facepalm": "🤦", "strong": "💪", "lol": "😂",
    // animals & nature
    "dog": "🐶", "cat": "🐱", "mouse": "🐭", "fox": "🦊", "bear": "🐻", "panda_face": "🐼", "koala": "🐨",
    "tiger": "🐯", "lion": "🦁", "cow": "🐮", "pig": "🐷", "frog": "🐸", "monkey_face": "🐵", "chicken": "🐔",
    "penguin": "🐧", "bird": "🐦", "unicorn": "🦄", "bee": "🐝", "bug": "🐛", "butterfly": "🦋", "snail": "🐌",
    "turtle": "🐢", "fish": "🐟", "dolphin": "🐬", "whale": "🐳", "paw_prints": "🐾", "sun": "☀️", "cloud": "☁️",
    "rainbow": "🌈", "snowflake": "❄️", "snowman": "⛄", "zap": "⚡", "umbrella": "☔", "droplet": "💧",
    "ocean": "🌊", "christmas_tree": "🎄", "earth_africa": "🌍", "moon": "🌙",
    // food & drink
    "pizza": "🍕", "hamburger": "🍔", "fries": "🍟", "hotdog": "🌭", "taco": "🌮", "popcorn": "🍿",
    "doughnut": "🍩", "cookie": "🍪", "cake": "🍰", "birthday": "🎂", "icecream": "🍦", "candy": "🍬",
    "lollipop": "🍭", "chocolate_bar": "🍫", "apple": "🍎", "banana": "🍌", "strawberry": "🍓",
    "watermelon": "🍉", "grapes": "🍇", "avocado": "🥑", "coffee": "☕", "tea": "🍵", "beer": "🍺",
    "wine_glass": "🍷", "cocktail": "🍸", "champagne": "🍾",
    // activity, objects & travel
    "soccer": "⚽", "basketball": "🏀", "football": "🏈", "baseball": "⚾", "tennis": "🎾", "trophy": "🏆",
    "medal": "🏅", "dart": "🎯", "game_die": "🎲", "video_game": "🎮", "musical_note": "🎵", "notes": "🎶",
    "guitar": "🎸", "microphone": "🎤", "headphones": "🎧", "art": "🎨", "camera": "📷", "iphone": "📱",
    "computer": "💻", "money_with_wings": "💸", "moneybag": "💰", "dollar": "💵", "mag": "🔍", "link": "🔗",
    "pushpin": "📌", "calendar": "📅", "memo": "📝", "pencil": "📝", "book": "📖", "books": "📚", "email": "✉️",
    "package": "📦", "rocket": "🚀", "airplane": "✈️", "car": "🚗", "bike": "🚲", "house": "🏠", "school": "🏫",
    // flags & misc
    "checkered_flag": "🏁", "tada_alias": "🎉", "jack_o_lantern": "🎃", "santa": "🎅",
]
