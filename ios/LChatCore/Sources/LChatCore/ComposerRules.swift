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

public enum BlockTrigger: Equatable {
    case bullet
    case ordered(start: Int)
    case quote
    case fence
}

// Order matters: strong before em, so the ** closer never half-fires * (the
// composer-pm.js comment, kept).
private let inlineRules: [(NSRegularExpression, RuleMark)] = [
    (try! NSRegularExpression(pattern: "\\*\\*([^*\\s](?:[^*]*[^*\\s])?)\\*\\*$"), .bold),
    (try! NSRegularExpression(pattern: "(?<!\\*)\\*([^*\\s](?:[^*]*[^*\\s])?)\\*$"), .italic),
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

private let bulletRE = try! NSRegularExpression(pattern: "^\\s*([-*])\\s$")
private let orderedRE = try! NSRegularExpression(pattern: "^(\\d+)\\.\\s$")
private let quoteRE = try! NSRegularExpression(pattern: "^\\s*>\\s$")
private let fenceRE = try! NSRegularExpression(pattern: "^```$")

public func blockTrigger(lineUpToCaret line: String) -> BlockTrigger? {
    let ns = line as NSString
    let full = NSRange(location: 0, length: ns.length)
    if bulletRE.firstMatch(in: line, range: full) != nil { return .bullet }
    if let m = orderedRE.firstMatch(in: line, range: full) {
        return .ordered(start: Int(ns.substring(with: m.range(at: 1))) ?? 1)
    }
    if quoteRE.firstMatch(in: line, range: full) != nil { return .quote }
    if fenceRE.firstMatch(in: line, range: full) != nil { return .fence }
    return nil
}
