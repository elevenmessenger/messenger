import Foundation

// The native mirror of web/static/format.js's rich-token pipeline — the same
// regexes, the same precedence (links first, never formatted inside), the same
// flat single-level output — so a message formats identically in both feeds.
// Keep in lockstep with format.js; parity cases from test/format.test.mjs run
// in RichTextTests. Block-level structure (``` fences, > quotes) is a follow-up.

public enum RichToken: Equatable {
    case text(String)
    case link(String, URL)     // display text + validated http(s) href
    case bold(String)
    case italic(String)
    case boldItalic(String)    // ***both*** — the one combined mark
    case strike(String)
    case code(String)
}

// format.js URL_RE / TRAILING / SCHEME_RE / WWW_RE, via ICU (NSRegularExpression)
// so the lookbehind/lookahead in FORMAT_RE work identically.
private let urlRE = try! NSRegularExpression(
    pattern: "https?://[^\\s<]+|www\\.[^\\s<]+|[a-z0-9][a-z0-9-]*(?:\\.[a-z0-9-]+)+(?:/[^\\s<]*)?",
    options: [.caseInsensitive])
// Emphasis markers join the strip (format.js twin): "**github.com/apps/x**"
// must not get the closing ** swallowed into the href.
private let trailingRE = try! NSRegularExpression(pattern: "[.,!?;:'\")\\]}*_~`]+$")
private let formatRE = try! NSRegularExpression(
    pattern: "`([^`\\n]+)`|\\*\\*\\*([^*\\n]+)\\*\\*\\*|\\*\\*([^*\\n]+)\\*\\*|\\*([^*\\n]+)\\*|(?<![\\w])_([^_\\n]+)_(?![\\w])|~([^~\\n]+)~")

// format.js BARE_TLDS: scheme-less "host.tld" links only for real TLDs, so
// node.js / index.html / main.go stay plain text.
private let bareTLDs: Set<String> = Set(
    ("com org net edu gov int io ie co dev app ai me tv fm gg news info biz xyz " +
     "eu uk us ca au nz de fr es it nl se no fi dk pl pt be ch at gr jp kr cn in " +
     "br mx za ru").split(separator: " ").map(String.init))

// format.js linkHref: the http(s) href for a matched token, or nil.
private func linkHref(_ token: String) -> URL? {
    let lower = token.lowercased()
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return URL(string: token) }
    if lower.hasPrefix("www.") { return URL(string: "https://" + token) }
    let host = token.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? token
    let labels = host.split(separator: ".")
    if labels.count >= 2, bareTLDs.contains(labels.last!.lowercased()) {
        return URL(string: "https://" + token)
    }
    return nil
}

private func ns(_ s: String) -> NSString { s as NSString }

// format.js tokenizeText: split into plain text + validated links.
func tokenizeText(_ text: String) -> [(text: String, href: URL?)] {
    let str = ns(text)
    var tokens: [(String, URL?)] = []
    var last = 0
    for m in urlRE.matches(in: text, range: NSRange(location: 0, length: str.length)) {
        var urlRange = m.range
        var trail = ""
        let match = str.substring(with: m.range)
        if let t = trailingRE.firstMatch(in: match, range: NSRange(location: 0, length: ns(match).length)) {
            trail = ns(match).substring(with: t.range)
            urlRange.length -= t.range.length
        }
        let url = str.substring(with: urlRange)
        let lower = url.lowercased()
        let bare = !lower.hasPrefix("http://") && !lower.hasPrefix("https://") && !lower.hasPrefix("www.")
        // A scheme-less candidate glued to a preceding word char or '@' is
        // mid-word or an email's domain — leave it as plain text.
        if bare, m.range.location > 0 {
            let prev = str.substring(with: NSRange(location: m.range.location - 1, length: 1))
            if prev.range(of: "[\\w@.]", options: .regularExpression) != nil { continue }
        }
        guard let href = linkHref(url) else { continue } // node.js / index.html — not a link
        if m.range.location > last {
            tokens.append((str.substring(with: NSRange(location: last, length: m.range.location - last)), nil))
        }
        tokens.append((url, href))
        if !trail.isEmpty { tokens.append((trail, nil)) }
        last = m.range.location + m.range.length
    }
    if last < str.length {
        tokens.append((str.substring(from: last), nil))
    }
    if tokens.isEmpty { tokens.append(("", nil)) }
    return tokens
}

// format.js formatSegment: inline `code` / ***bold italic*** / **bold** /
// *italic* / _italic_ / ~strike~.
private func formatSegment(_ text: String, into out: inout [RichToken]) {
    let str = ns(text)
    var last = 0
    for m in formatRE.matches(in: text, range: NSRange(location: 0, length: str.length)) {
        if m.range.location > last {
            out.append(.text(str.substring(with: NSRange(location: last, length: m.range.location - last))))
        }
        let makers: [(Int, (String) -> RichToken)] = [
            (1, RichToken.code), (2, RichToken.boldItalic), (3, RichToken.bold),
            (4, RichToken.italic), (5, RichToken.italic), (6, RichToken.strike),
        ]
        for (group, make) in makers {
            let r = m.range(at: group)
            if r.location != NSNotFound {
                out.append(make(str.substring(with: r)))
                break
            }
        }
        last = m.range.location + m.range.length
    }
    if last < str.length {
        out.append(.text(str.substring(from: last)))
    }
}

/// format.js richTokens: ordered links + formatted runs + plain text; links
/// take precedence and are never formatted inside.
public func richTokens(_ text: String) -> [RichToken] {
    var out: [RichToken] = []
    for (t, href) in tokenizeText(text) {
        if let href {
            out.append(.link(t, href))
        } else {
            formatSegment(t, into: &out)
        }
    }
    return out.filter {
        if case .text("") = $0 { return false }
        return true
    }
}

// ---- block-level structure (format.js blockTokens) -------------------------

/// One block of a message, parsed BEFORE inline formatting so markers inside a
/// fence stay verbatim: normal text, a ``` fence (rendered verbatim), or a run
/// of "> " quote lines (markers stripped, still inline-formatted).
public enum BlockToken: Equatable {
    case p(String)
    case code(String, lang: String)
    case quote(String)
}

private let fenceRE = try! NSRegularExpression(pattern: "^\\s*```(.*)$")
private let quoteRE = try! NSRegularExpression(pattern: "^\\s*> ?(.*)$")

private func match(_ re: NSRegularExpression, _ line: String) -> String? {
    let ns = line as NSString
    guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return ns.substring(with: m.range(at: 1))
}

/// format.js blockTokens, ported line-for-line (the eight parity cases from
/// test/format.test.mjs run in RichTextTests).
public func blockTokens(_ text: String) -> [BlockToken] {
    let lines = text.components(separatedBy: "\n")
    // Fast path: no block markers anywhere — one plain block, text untouched.
    if !lines.contains(where: { match(fenceRE, $0) != nil || match(quoteRE, $0) != nil }) {
        return [.p(text)]
    }
    var blocks: [BlockToken] = []
    var plain: [String] = []
    func flush(beforeBlock: Bool) {
        // Trim blank lines that only exist to separate text from a block.
        if !blocks.isEmpty { while let f = plain.first, f.trimmingCharacters(in: .whitespaces).isEmpty { plain.removeFirst() } }
        if beforeBlock { while let l = plain.last, l.trimmingCharacters(in: .whitespaces).isEmpty { plain.removeLast() } }
        if !plain.isEmpty { blocks.append(.p(plain.joined(separator: "\n"))) }
        plain = []
    }
    var i = 0
    while i < lines.count {
        // An opening fence's info string never contains a backtick — that's an
        // inline-code line ("```js``` opens a fence"), not a block.
        if let info = match(fenceRE, lines[i]), !info.contains("`") {
            flush(beforeBlock: true)
            var body: [String] = []
            i += 1
            while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) != "```" {
                body.append(lines[i])
                i += 1
            }
            i += 1 // skip the closing fence; an unterminated fence runs to the end
            blocks.append(.code(body.joined(separator: "\n"),
                                lang: info.trimmingCharacters(in: .whitespaces)))
            continue
        }
        if let first = match(quoteRE, lines[i]) {
            flush(beforeBlock: true)
            var body = [first]
            i += 1
            while i < lines.count, let q = match(quoteRE, lines[i]) {
                body.append(q)
                i += 1
            }
            blocks.append(.quote(body.joined(separator: "\n")))
            continue
        }
        plain.append(lines[i])
        i += 1
    }
    flush(beforeBlock: false)
    if blocks.isEmpty { blocks.append(.p("")) }
    return blocks
}

/// format.js firstLink: the first URL in a message, skipping code fences —
/// what the link-preview card unfurls.
public func firstLink(_ text: String) -> URL? {
    for block in blockTokens(text) {
        switch block {
        case .code:
            continue
        case .p(let body), .quote(let body):
            if let hit = tokenizeText(body).first(where: { $0.href != nil })?.href {
                return hit
            }
        }
    }
    return nil
}

/// Every URL in a message, in order, skipping code fences — firstLink's loop
/// without the early return. The Links tab is an inventory (the web extractor
/// in threadmedia.js extracts every href the same way), so the same URL
/// posted twice is two entries.
public func allLinks(_ text: String) -> [URL] {
    var out: [URL] = []
    for block in blockTokens(text) {
        switch block {
        case .code:
            continue
        case .p(let body), .quote(let body):
            out.append(contentsOf: tokenizeText(body).compactMap { $0.href })
        }
    }
    return out
}

// Compiled once — youtubeId runs from every link-bearing bubble's body, and
// NSRegularExpression construction is the expensive half.
private let ytStartRE = try! NSRegularExpression(pattern: "^(?:(\\d+)h)?(?:(\\d+)m)?(?:(\\d+)s)?$")

/// format.js youtubeId: parse a YouTube URL into (id, start seconds), or nil
/// for anything else. Covers the shapes people paste: watch?v=, youtu.be/,
/// /shorts/, /live/, /embed/, /v/, with t= / start= offsets (90, 90s, 1h2m3s).
public func youtubeId(_ url: URL) -> (id: String, start: Int)? {
    guard let scheme = url.scheme, scheme == "http" || scheme == "https",
          var host = url.host()?.lowercased() else { return nil }
    if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
    if host.hasPrefix("m.") { host = String(host.dropFirst(2)) }
    let segments = url.path().split(separator: "/").map(String.init)
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func param(_ name: String) -> String? { query.first { $0.name == name }?.value }
    var id = ""
    if host == "youtu.be" {
        id = segments.first ?? ""
    } else if host == "youtube.com" || host == "youtube-nocookie.com" || host == "music.youtube.com" {
        if url.path() == "/watch" {
            id = param("v") ?? ""
        } else if let first = segments.first, ["shorts", "live", "embed", "v"].contains(first) {
            id = segments.count > 1 ? segments[1] : ""
        }
    } else {
        return nil
    }
    guard id.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
    let t = param("t") ?? param("start") ?? ""
    var start = 0
    if t.range(of: "^\\d+s?$", options: .regularExpression) != nil {
        start = Int(t.hasSuffix("s") ? String(t.dropLast()) : t) ?? 0
    } else if let m = ytStartRE
        .firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) {
        let ns = t as NSString
        func group(_ i: Int) -> Int {
            m.range(at: i).location == NSNotFound ? 0 : Int(ns.substring(with: m.range(at: i))) ?? 0
        }
        if (1...3).contains(where: { m.range(at: $0).location != NSNotFound }) {
            start = group(1) * 3600 + group(2) * 60 + group(3)
        }
    }
    return (id, start)
}

/// format.js emojiOnlyCount: 1–3 emoji (and nothing else) → their count, else 0.
/// Drives the web's jumbo-emoji treatment (large, bubble-less).
public func emojiOnlyCount(_ text: String) -> Int {
    let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return 0 }
    var count = 0
    for ch in s {
        if ch.isWhitespace { continue }        // whitespace between emoji is allowed
        guard ch.isChatEmoji else { return 0 } // a non-emoji grapheme → it's text
        count += 1
        if count > 3 { return 0 }              // more than 3 → normal message
    }
    return count
}

private extension Character {
    // A grapheme that renders as emoji: an emoji-presentation scalar, or an
    // emoji scalar forced pictographic by a variation selector / multi-scalar
    // sequence (flags, ZWJ families, skin tones). Digits/# stay text.
    var isChatEmoji: Bool {
        guard let first = unicodeScalars.first, first.properties.isEmoji else { return false }
        return first.properties.isEmojiPresentation || unicodeScalars.count > 1
    }
}
