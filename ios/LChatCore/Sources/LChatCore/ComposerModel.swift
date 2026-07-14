import Foundation

// The native composer's document model (issue #890) — the twin of the web
// composer's ProseMirror doc, flattened to what a TextKit editor can derive
// in one linear scan: lines with a block kind and styled runs. Pure
// Foundation; every rule here is headless-testable (ComposerModelTests), and
// the serializer over it (ComposerSerialize.swift) is pinned byte-for-byte to
// the web by Fixtures/composer-serialize-vector.json.
//
// Scope (stated in the vector file too): no nested blocks, no links, no
// breaks inside list items — unreachable from composer typing on both
// platforms (web binds neither sinkListItem nor Tab; native edit-load is
// literal and paste is plain).

// MARK: - Inline

public struct InlineStyle: Equatable, Hashable {
    public var bold: Bool
    public var italic: Bool
    public var strike: Bool
    public var code: Bool // exclusive: the editor never combines code with others

    public init(bold: Bool = false, italic: Bool = false, strike: Bool = false, code: Bool = false) {
        self.bold = bold
        self.italic = italic
        self.strike = strike
        self.code = code
    }

    public static let plain = InlineStyle()
    public var isPlain: Bool { !bold && !italic && !strike && !code }
}

public struct RichRun: Equatable {
    public var text: String // never contains "\n"
    public var style: InlineStyle

    public init(_ text: String, style: InlineStyle = .plain) {
        self.text = text
        self.style = style
    }
}

// A paragraph/quote's inline content: styled runs and hard breaks. A break
// carries the style of the "\n" itself — the web's marked-break rule: typed
// Shift+Enter inserts a PLAIN break (**a**\n**b**); a select-across-lines
// style toggle styles the break too (**a\nb**).
public enum InlineNode: Equatable {
    case run(RichRun)
    case brk(InlineStyle)
}

// MARK: - Lines (what the editor derives from NSTextStorage)

public enum LineKind: Equatable, Hashable {
    case paragraph
    case bullet
    case ordered(Int) // the displayed number; grouping normalizes to the run's first
    case quote
    case fence(lang: String) // every line of a fence carries this; lang from the first
}

public struct ComposerLine: Equatable {
    public var kind: LineKind
    public var runs: [RichRun]
    public var joinStyle: InlineStyle // marks on this line's trailing "\n"

    public init(kind: LineKind = .paragraph, runs: [RichRun] = [], joinStyle: InlineStyle = .plain) {
        self.kind = kind
        self.runs = runs
        self.joinStyle = joinStyle
    }
}

// MARK: - Blocks (what the serializer consumes)

public enum ComposerBlock: Equatable {
    case paragraph([InlineNode])
    case bullet(items: [[RichRun]]) // flat, single-line items
    case ordered(start: Int, items: [[RichRun]])
    case quote([InlineNode]) // one paragraph of inlines
    case fence(lang: String, text: String) // verbatim, lines joined "\n"
}

// Group maximal same-kind line runs into blocks — the deterministic bridge
// from storage-derived lines to the serializer's input.
public func composerBlocks(_ lines: [ComposerLine]) -> [ComposerBlock] {
    var out: [ComposerBlock] = []
    var i = 0
    func inlines(_ group: [ComposerLine]) -> [InlineNode] {
        var nodes: [InlineNode] = []
        for (j, line) in group.enumerated() {
            nodes.append(contentsOf: line.runs.map { .run($0) })
            if j < group.count - 1 { nodes.append(.brk(line.joinStyle)) }
        }
        return nodes
    }
    while i < lines.count {
        let kind = lines[i].kind
        var j = i
        func sameGroup(_ k: LineKind) -> Bool {
            switch (kind, k) {
            case (.paragraph, .paragraph), (.bullet, .bullet), (.quote, .quote), (.ordered, .ordered):
                return true
            case (.fence, .fence):
                return true // one fence per contiguous run; lang comes from its first line
            default:
                return false
            }
        }
        while j < lines.count, sameGroup(lines[j].kind) { j += 1 }
        let group = Array(lines[i..<j])
        switch kind {
        case .paragraph:
            out.append(.paragraph(inlines(group)))
        case .quote:
            out.append(.quote(inlines(group)))
        case .bullet:
            out.append(.bullet(items: group.map { $0.runs }))
        case .ordered(let start):
            out.append(.ordered(start: start, items: group.map { $0.runs }))
        case .fence(let lang):
            out.append(.fence(lang: lang, text: group.map { line in line.runs.map(\.text).joined() }.joined(separator: "\n")))
        }
        i = j
    }
    return out
}

// MARK: - External sets (edit-load / clear / pushback)

// The ONLY way text enters the model from outside: literal plain content.
// Never infers block kinds or marks — this is what guarantees byte-identical
// edit round-trips (serializeComposer(plainModel(s)) == s, fuzz-tested).
public func plainModel(_ text: String) -> [ComposerBlock] {
    var nodes: [InlineNode] = []
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    for (i, line) in lines.enumerated() {
        if i > 0 { nodes.append(.brk(.plain)) }
        if !line.isEmpty { nodes.append(.run(RichRun(String(line)))) }
    }
    return [.paragraph(nodes)]
}

// MARK: - Display text (the typeahead space)

// The storage-string twin: what the editor's content-only NSTextStorage holds
// — blocks joined by "\n", breaks as "\n", no markers, no block prefixes.
// This equals the web composer's docText, so composerToken keeps running over
// the raw field text with today's exact caret handling.
public func displayText(_ blocks: [ComposerBlock]) -> String {
    var parts: [String] = []
    for block in blocks {
        switch block {
        case .paragraph(let nodes), .quote(let nodes):
            var s = ""
            for node in nodes {
                switch node {
                case .run(let run): s += run.text
                case .brk: s += "\n"
                }
            }
            parts.append(s)
        case .bullet(let items):
            parts.append(items.map { $0.map(\.text).joined() }.joined(separator: "\n"))
        case .ordered(_, let items):
            parts.append(items.map { $0.map(\.text).joined() }.joined(separator: "\n"))
        case .fence(_, let text):
            parts.append(text)
        }
    }
    return parts.joined(separator: "\n")
}
