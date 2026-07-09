import Foundation

// The bridge between a rich-text composer and the wire's marker grammar
// (format.js / RichText.swift): a draft is modelled as a flat list of styled
// runs, serialized to markers on send and parsed back for edit-loads. Pure
// Foundation — the UIKit NSAttributedString adapter lives with ComposerField;
// this half is shared so the Mac's native composer can reuse it.
//
// The grammar is single-level (no nesting) with one combined form:
//   `code`   ***bold italic***   **bold**   *italic*   ~strike~
// so a run can't carry every style combination. serializeRuns resolves the
// inexpressible ones by priority: code wins outright, then bold/italic
// (together as ***), and strike only stands alone — a strike combined with
// bold/italic keeps the bold/italic and drops the strike.

/// A stretch of draft text with one uniform style.
public struct RichRun: Equatable {
    public var text: String
    public var bold: Bool
    public var italic: Bool
    public var strike: Bool
    public var code: Bool

    public init(_ text: String, bold: Bool = false, italic: Bool = false,
                strike: Bool = false, code: Bool = false) {
        self.text = text
        self.bold = bold
        self.italic = italic
        self.strike = strike
        self.code = code
    }

    public var isPlain: Bool { !bold && !italic && !strike && !code }

    public func sameStyle(as other: RichRun) -> Bool {
        bold == other.bold && italic == other.italic && strike == other.strike && code == other.code
    }

    /// The marker pair for this style, resolved by the priority above; nil for
    /// plain runs. Italic serializes as `*`, never `_` — the underscore form
    /// needs word boundaries (file_names), the asterisk works mid-word too.
    /// Public for the composer's caret math (mapping display offsets to
    /// serialized offsets needs marker lengths).
    public var marker: String? {
        if code { return "`" }
        if bold && italic { return "***" }
        if bold { return "**" }
        if italic { return "*" }
        if strike { return "~" }
        return nil
    }
}

/// Serialize composer runs to marker text. Markers can't span newlines (the
/// grammar is per-line), so a styled run is split and each line wrapped on its
/// own; whitespace-only stretches stay unwrapped (`**  **` is noise, and the
/// style is invisible on spaces anyway). A styled run whose text contains its
/// own marker char will mis-parse on the receiver — the same edge web users
/// typing markers by hand have always had; there is no escaping in the grammar.
public func serializeRuns(_ runs: [RichRun]) -> String {
    var out = ""
    for run in runs {
        guard !run.text.isEmpty else { continue }
        guard let marker = run.marker else {
            out += run.text
            continue
        }
        // Split keeping empty segments so "a\n\nb" keeps both newlines.
        let lines = run.text.split(separator: "\n", omittingEmptySubsequences: false)
        out += lines.map { line in
            let s = String(line)
            if s.isEmpty || s.allSatisfy({ $0 == " " || $0 == "\t" }) { return s }
            return marker + s + marker
        }.joined(separator: "\n")
    }
    return out
}

/// Parse marker text back into runs (the edit-load direction), via the same
/// richTokens the feed renders with — so the composer shows exactly what the
/// bubble showed. Links flatten to plain text (the composer styles nothing
/// about them; their text round-trips verbatim). Adjacent same-style runs
/// coalesce so the output is canonical.
public func parseRuns(_ text: String) -> [RichRun] {
    var runs: [RichRun] = []
    func push(_ run: RichRun) {
        guard !run.text.isEmpty else { return }
        if let last = runs.last, last.sameStyle(as: run) {
            runs[runs.count - 1].text += run.text
        } else {
            runs.append(run)
        }
    }
    for token in richTokens(text) {
        switch token {
        case .text(let s): push(RichRun(s))
        case .link(let s, _): push(RichRun(s))
        case .bold(let s): push(RichRun(s, bold: true))
        case .italic(let s): push(RichRun(s, italic: true))
        case .boldItalic(let s): push(RichRun(s, bold: true, italic: true))
        case .strike(let s): push(RichRun(s, strike: true))
        case .code(let s): push(RichRun(s, code: true))
        }
    }
    return runs
}
