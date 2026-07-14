import Foundation

// The wire serializer for the native composer model (issue #890) — a
// byte-for-byte twin of the web's composer-md.js serializeDoc (a specialized
// port of prosemirror-markdown's renderInline state machine). Every rule here
// is pinned by Fixtures/composer-serialize-vector.json, generated FROM the
// web serializer: when the twins disagree, fix this file, never the vectors.
//
// The rules that matter:
// - Zero-escape plain text (never a backslash — old clients render them
//   literally); escapes only inside marked runs (* in em/strong, ~ in strike).
// - Mark rank em → strong → strike, outermost-first (***~x~***); marks
//   already open stay open across style changes (mixable continuation:
//   **bold *inner* bold**).
// - A break's marks survive only if the mark continues onto non-whitespace
//   text (**a\nb** from a styled break vs **a**\n**b** from a typed one).
// - expelEnclosingWhitespace: whitespace at a mark boundary moves outside
//   the markers; a whitespace-only styled run collapses to bare whitespace.
// - Code spans size delimiters past inner backticks and space-pad only when
//   the content contains a backtick. Strike is single ~. Lists are tight.

// MARK: - Marks

private enum Mark: Int, CaseIterable {
    case em, strong, strike // rank order: lower = outermost

    var delimiter: String {
        switch self {
        case .em: return "*"
        case .strong: return "**"
        case .strike: return "~"
        }
    }
}

private func marks(of style: InlineStyle) -> [Mark] {
    var out: [Mark] = []
    if style.italic { out.append(.em) }
    if style.bold { out.append(.strong) }
    if style.strike { out.append(.strike) }
    return out
}

private func escaped(_ text: String, style: InlineStyle) -> String {
    var out = text
    if style.bold || style.italic { out = out.replacingOccurrences(of: "*", with: "\\*") }
    if style.strike { out = out.replacingOccurrences(of: "~", with: "\\~") }
    return out
}

private func isWhitespace(_ s: String) -> Bool {
    !s.isEmpty && s.allSatisfy { $0 == " " || $0 == "\t" }
}

// MARK: - Inline state machine

// Literal-mode escaping for a plain run (format-as-you-type OFF): marker
// characters everywhere, block-forming syntax at line starts — the member's
// typed characters must RENDER as those characters in every feed.
private func escapeLiteralRun(_ text: String, atLineStart: Bool) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    for ch in text {
        if ch == "\\" || ch == "`" || ch == "*" || ch == "_" || ch == "~" { out.append("\\") }
        out.append(ch)
    }
    guard atLineStart else { return out }
    // ^(\s*)([->+])(\s) and ^(\s*\d+)\.(\s) — the web's guardLine, hand-rolled.
    var chars = Array(out)
    var i = 0
    while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 }
    if i < chars.count {
        if "->+".contains(chars[i]), i + 1 < chars.count, chars[i + 1] == " " || chars[i + 1] == "\t" {
            chars.insert("\\", at: i)
        } else {
            var j = i
            while j < chars.count, chars[j].isNumber { j += 1 }
            if j > i, j < chars.count, chars[j] == ".", j + 1 < chars.count, chars[j + 1] == " " || chars[j + 1] == "\t" {
                chars.insert("\\", at: j)
            }
        }
    }
    return String(chars)
}

private func renderInlines(_ nodes: [InlineNode], escapeLiterals: Bool = false, openedAtLineStart: Bool = true) -> String {
    // Pass 1 — break-mark filter: a break keeps a mark only if the mark
    // continues on the next node and that node is non-whitespace text.
    var filtered: [InlineNode] = []
    for (i, node) in nodes.enumerated() {
        guard case .brk(let style) = node else {
            filtered.append(node)
            continue
        }
        var kept = InlineStyle.plain
        if i + 1 < nodes.count, case .run(let next) = nodes[i + 1], !next.text.isEmpty, !isWhitespace(next.text) {
            kept.bold = style.bold && next.style.bold
            kept.italic = style.italic && next.style.italic
            kept.strike = style.strike && next.style.strike
        }
        filtered.append(.brk(kept))
    }

    // Pass 2 — expel enclosing whitespace: a styled run's leading/trailing
    // whitespace moves outside any mark that opens/closes at that boundary
    // (the expelled piece keeps the marks shared with its neighbour).
    var expelled: [InlineNode] = []
    func styleOf(_ node: InlineNode?) -> InlineStyle {
        switch node {
        case .run(let r): return r.style
        case .brk(let s): return s
        case nil: return .plain
        }
    }
    func intersection(_ a: InlineStyle, _ b: InlineStyle) -> InlineStyle {
        InlineStyle(bold: a.bold && b.bold, italic: a.italic && b.italic, strike: a.strike && b.strike, code: a.code && b.code)
    }
    for (i, node) in filtered.enumerated() {
        guard case .run(let run) = node, !run.style.isPlain, !run.style.code else {
            expelled.append(node)
            continue
        }
        var core = Substring(run.text)
        let lead = String(core.prefix(while: { $0 == " " || $0 == "\t" }))
        core = core.dropFirst(lead.count)
        var trailCount = 0
        for ch in core.reversed() {
            if ch == " " || ch == "\t" { trailCount += 1 } else { break }
        }
        let trail = String(core.suffix(trailCount))
        core = core.dropLast(trailCount)
        let prevStyle = styleOf(i > 0 ? filtered[i - 1] : nil)
        let nextStyle = styleOf(i + 1 < filtered.count ? filtered[i + 1] : nil)
        if !lead.isEmpty { expelled.append(.run(RichRun(lead, style: intersection(run.style, prevStyle)))) }
        if !core.isEmpty { expelled.append(.run(RichRun(String(core), style: run.style))) }
        if !trail.isEmpty { expelled.append(.run(RichRun(trail, style: intersection(run.style, nextStyle)))) }
    }

    // Pass 3 — emit with an active-mark stack. Marks already open stay open
    // when the new node still wants them (longest keepable prefix of the
    // stack); the rest close top-down; new marks open in rank order.
    var out = ""
    var active: [Mark] = []
    func closeDownTo(_ desired: [Mark]) {
        var keep = 0
        while keep < active.count, desired.contains(active[keep]) { keep += 1 }
        while active.count > keep {
            out += active.removeLast().delimiter
        }
    }
    func open(_ desired: [Mark]) {
        for mark in desired where !active.contains(mark) {
            out += mark.delimiter
            active.append(mark)
        }
    }
    for node in expelled {
        switch node {
        case .run(let run) where run.style.code:
            closeDownTo([])
            // Delimiters sized past the content's longest backtick run, with
            // one space of padding whenever the content holds any backtick.
            var longest = 0
            var current = 0
            for ch in run.text {
                current = ch == "`" ? current + 1 : 0
                longest = max(longest, current)
            }
            let delim = String(repeating: "`", count: longest + 1)
            let pad = longest > 0 ? " " : ""
            out += delim + pad + run.text + pad + delim
        case .run(let run):
            let desired = marks(of: run.style)
            closeDownTo(desired)
            open(desired)
            if escapeLiterals, run.style.isPlain {
                out += escapeLiteralRun(run.text, atLineStart: out.isEmpty ? openedAtLineStart : out.hasSuffix("\n"))
            } else {
                out += escaped(run.text, style: run.style)
            }
        case .brk(let style):
            closeDownTo(marks(of: style))
            out += "\n"
        }
    }
    closeDownTo([])
    return out
}

// MARK: - Blocks

public func serializeComposer(_ blocks: [ComposerBlock], escapeLiterals: Bool = false) -> String {
    var parts: [String] = []
    for block in blocks {
        switch block {
        case .paragraph(let nodes):
            parts.append(renderInlines(nodes, escapeLiterals: escapeLiterals))
        case .quote(let nodes):
            // "> " before every emitted line — including empty ones, which
            // keep the trailing space ("> a\n> \n> b"), matching the web.
            let body = renderInlines(nodes)
            parts.append(body.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n"))
        case .bullet(let items):
            parts.append(items.map { "- " + renderInlines($0.map { .run($0) }) }.joined(separator: "\n"))
        case .ordered(let start, let items):
            let width = String(start + items.count - 1).count
            parts.append(items.enumerated().map { i, runs in
                let num = String(start + i)
                return String(repeating: " ", count: width - num.count) + num + ". " + renderInlines(runs.map { .run($0) })
            }.joined(separator: "\n"))
        case .fence(let lang, let text):
            // Opening run sized past any ≥3-backtick run inside; tildes and
            // shorter runs never grow it. Empty fences collapse to two lines.
            var longest = 0
            var current = 0
            for ch in text {
                current = ch == "`" ? current + 1 : 0
                if current >= 3 { longest = max(longest, current) }
            }
            let delim = String(repeating: "`", count: max(3, longest == 0 ? 0 : longest + 1))
            parts.append(text.isEmpty ? delim + lang + "\n" + delim : delim + lang + "\n" + text + "\n" + delim)
        }
    }
    return parts.joined(separator: "\n\n")
}
