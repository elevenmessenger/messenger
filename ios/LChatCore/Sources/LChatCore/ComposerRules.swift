import Foundation

// The format-as-you-type brain (issue #890) — the native twin of the input
// rules in web/static/composer-pm.js. Pure string-in, decision-out, so the
// regex semantics are headless-testable; the editors (ComposerField /
// MacComposerField) own WHEN to consult it (single typed characters only,
// never during IME composition, never inside code) and how to apply the edit.
//
// The regex literals are transliterated from composer-pm.js and drift-gated:
// ComposerRulesTests greps them out of the web file (the ComposerTypeaheadTests
// pattern), so a web-side rule change fails the native build until mirrored.

public enum RuleMark: Equatable {
    case bold, italic, code, strike
}

public struct InlineCompletion: Equatable {
    public let replaceRange: Range<Int> // UTF-16 offsets, relative to the given line
    public let content: String
    public let mark: RuleMark
}

// Order matters: strong before em, so the ** closer never half-fires * (the
// composer-pm.js comment, kept). Underscores italicize too — never intraword
// (the lookbehind keeps snake_case whole). Block conversion was deliberately
// removed (composers stick to the inline basics; blocks stay render-only).
private let inlineRules: [(NSRegularExpression, RuleMark)] = [
    (try! NSRegularExpression(pattern: "\\*\\*([^*\\s](?:[^*]*[^*\\s])?)\\*\\*$"), .bold),
    (try! NSRegularExpression(pattern: "(?<!\\*)\\*([^*\\s](?:[^*]*[^*\\s])?)\\*$"), .italic),
    (try! NSRegularExpression(pattern: "(?<![\\w_])_([^_\\s](?:[^_]*[^_\\s])?)_$"), .italic),
    (try! NSRegularExpression(pattern: "`([^`\\s](?:[^`]*[^`\\s])?)`$"), .code),
    (try! NSRegularExpression(pattern: "(?<!~)~([^~\\s](?:[^~]*[^~\\s])?)~$"), .strike),
]

// The text from the start of the caret's line up to the caret. Returns the
// completion to apply (replace the marker span with styled content) or nil.
public func inlineCompletion(lineUpToCaret line: String) -> InlineCompletion? {
    let ns = line as NSString
    let full = NSRange(location: 0, length: ns.length)
    for (re, mark) in inlineRules {
        guard let m = re.firstMatch(in: line, range: full), m.range.location != NSNotFound else { continue }
        let content = ns.substring(with: m.range(at: 1))
        return InlineCompletion(replaceRange: m.range.location..<(m.range.location + m.range.length), content: content, mark: mark)
    }
    return nil
}


