import Foundation

// The bridge between a TextKit editor's NSAttributedString and the composer
// model (#890 stage 2): style truth lives in ONE semantic attribute —
// .composerStyle — and rendering attributes (fonts, strikethrough, colors)
// are derived FROM it by the editor. Never the reverse: sniffing font traits
// broke under Dynamic Type and fallback fonts in attempt one, and an
// attribute the editor forgot to derive is a visual bug, not a wire bug.
//
// The adapter below is pure Foundation, so the storage→model derivation is
// unit-tested headlessly (ComposerAttributesTests) with synthetic strings.

public extension NSAttributedString.Key {
    static let composerStyle = NSAttributedString.Key("lchat.composerStyle")
}

// The attribute value. A class with value equality: AppKit/UIKit coalesce
// attribute runs by isEqual, so two separately-created attrs of the same
// style must compare equal or every keystroke fragments the storage.
public final class ComposerStyleAttr: NSObject {
    public let style: InlineStyle
    public init(_ style: InlineStyle) { self.style = style }

    public override func isEqual(_ object: Any?) -> Bool {
        (object as? ComposerStyleAttr)?.style == style
    }
    public override var hash: Int {
        var hasher = Hasher()
        hasher.combine(style)
        return hasher.finalize()
    }
}

// Attributed contents → the inline nodes of one paragraph (stage-2 scope:
// blocks arrive in stage 3 with the line-kind attribute). Text runs split at
// "\n"; each "\n" becomes a .brk carrying the style of the "\n" CHARACTER
// itself — the marked-break contract: a typed Shift+Return inserts a plain
// "\n" (**a**\n**b** on the wire), a select-across-lines style toggle styles
// the "\n" too (**a\nb**).
public func composerInlineNodes(of a: NSAttributedString) -> [InlineNode] {
    var nodes: [InlineNode] = []
    let str = a.string as NSString
    a.enumerateAttribute(.composerStyle, in: NSRange(location: 0, length: a.length)) { value, range, _ in
        let style = (value as? ComposerStyleAttr)?.style ?? .plain
        let segments = str.substring(with: range).split(separator: "\n", omittingEmptySubsequences: false)
        for (i, segment) in segments.enumerated() {
            if i > 0 { nodes.append(.brk(style)) }
            guard !segment.isEmpty else { continue }
            // Coalesce with a preceding same-style run (rendering-only
            // attribute changes can fragment runs the grammar doesn't see).
            if case .run(let last) = nodes.last, last.style == style {
                nodes[nodes.count - 1] = .run(RichRun(last.text + segment, style: style))
            } else {
                nodes.append(.run(RichRun(String(segment), style: style)))
            }
        }
    }
    return nodes
}

// The editor's wire form: what sends when the draft was composed rich.
// For an unstyled, unkinded draft this equals the display string byte-for-
// byte (the zero-escape guarantee, fuzz-pinned in ComposerSerializeTests);
// kinded lines (lists, quotes, fences — stage 3) group into blocks first.
public func composerMarkdown(of a: NSAttributedString) -> String {
    serializeComposer(composerBlocks(composerLines(of: a)))
}

// MARK: - Blocks (#890 stage 3)

public extension NSAttributedString.Key {
    static let composerLineKind = NSAttributedString.Key("lchat.composerLineKind")
}

// The block kind of a line, as an attribute spanning the line (including its
// trailing "\n"). Value-equal for run coalescing, like ComposerStyleAttr.
public final class ComposerLineKindAttr: NSObject {
    public let kind: LineKind
    public init(_ kind: LineKind) { self.kind = kind }

    public override func isEqual(_ object: Any?) -> Bool {
        (object as? ComposerLineKindAttr)?.kind == kind
    }
    public override var hash: Int {
        var hasher = Hasher()
        hasher.combine(kind)
        return hasher.finalize()
    }
}

// Attributed contents → composer lines: text split at "\n", each line carrying
// its kind (from the attribute at the line's first character — the trailing
// "\n" decides only for empty lines), its styled runs, and the style of the
// "\n" that joins it to the next (the marked-break contract).
public func composerLines(of a: NSAttributedString) -> [ComposerLine] {
    let ns = a.string as NSString
    var lines: [ComposerLine] = []
    var lineStart = 0
    func kindAt(_ index: Int) -> LineKind {
        guard index < a.length else { return .paragraph }
        return (a.attribute(.composerLineKind, at: index, effectiveRange: nil) as? ComposerLineKindAttr)?.kind ?? .paragraph
    }
    func styleAt(_ index: Int) -> InlineStyle {
        guard index < a.length else { return .plain }
        return (a.attribute(.composerStyle, at: index, effectiveRange: nil) as? ComposerStyleAttr)?.style ?? .plain
    }
    func runs(in range: NSRange) -> [RichRun] {
        var out: [RichRun] = []
        guard range.length > 0 else { return out }
        a.enumerateAttribute(.composerStyle, in: range) { value, subRange, _ in
            let style = (value as? ComposerStyleAttr)?.style ?? .plain
            let text = ns.substring(with: subRange)
            if case .some(let last) = out.last, last.style == style {
                out[out.count - 1] = RichRun(last.text + text, style: style)
            } else {
                out.append(RichRun(text, style: style))
            }
        }
        return out
    }
    var i = 0
    while i <= a.length {
        let nl = ns.range(of: "\n", range: NSRange(location: i, length: a.length - i))
        let lineEnd = nl.location == NSNotFound ? a.length : nl.location
        let lineRange = NSRange(location: lineStart, length: lineEnd - lineStart)
        let kind = lineRange.length > 0 ? kindAt(lineRange.location) : kindAt(lineEnd)
        let joinStyle = nl.location == NSNotFound ? InlineStyle.plain : styleAt(nl.location)
        lines.append(ComposerLine(kind: kind, runs: runs(in: lineRange), joinStyle: joinStyle))
        if nl.location == NSNotFound { break }
        i = nl.location + 1
        lineStart = i
    }
    return lines
}
