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
// For an unstyled draft this equals the display string byte-for-byte (the
// zero-escape guarantee, fuzz-pinned in ComposerSerializeTests).
public func composerMarkdown(of a: NSAttributedString, escapeLiterals: Bool = false) -> String {
    serializeComposer([.paragraph(composerInlineNodes(of: a))], escapeLiterals: escapeLiterals)
}
