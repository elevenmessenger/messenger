import SwiftUI
import AppKit
import LChatCore

// The Mac native composer's text input — the NSTextView-backed field the old
// SwiftUI TextField couldn't be (no selection access, no attributed text, no
// caret for the typeahead). The AppKit twin of iOS's ComposerField, sharing its
// contract exactly:
//
// - Rich text in the box: ⌘B/⌘I toggle bold/italic on the selection (or the
//   typing style at a bare caret), like Messages. ⌘U is swallowed — the marker
//   grammar has no underline, and a style that silently vanishes on send would
//   be a lie.
// - The `text` binding stays a plain String holding the wire's marker form
//   (**bold** / *italic* / ***both*** — RichTextEdit.swift), so the send path,
//   slash commands and drafts are untouched. Serialize on every change; parse
//   on external sets (an edit-load shows glyphs, not asterisks).
// - Return sends, Shift/Option+Return inserts a newline (the desktop
//   shouldSend split); the typeahead gets first claim on ↑↓/Tab/Return/Esc via
//   the handler closures, and ↑ on an empty draft edits your last message.
// - `caret` reports a UTF-16 offset into the *serialized* text — real caret
//   tracking for the typeahead (the old field could only assume caret-at-end).
struct MacComposerField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var caret: Binding<Int>? = nil
    var placeholder: String = ""
    var fontSize: CGFloat
    var isDisabled: Bool = false
    var onSend: () -> Void
    // Typeahead/shortcut hooks — each returns whether it consumed the key.
    var onMoveUp: () -> Bool = { false }
    var onMoveDown: () -> Bool = { false }
    var onAccept: () -> Bool = { false }   // Tab / Return over an open typeahead
    var onEscape: () -> Bool = { false }
    // Stage images / file URLs from a paste; returns whether anything staged.
    // nil in a default-command thread (text-only surface, like the web).
    var onStagePaste: ((NSPasteboard) -> Bool)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let tv = ComposerTextView()
        tv.baseFontSize = fontSize
        tv.delegate = context.coordinator
        tv.onFocusChange = { [weak coordinator = context.coordinator] has in
            guard let parent = coordinator?.parent else { return }
            if parent.focused != has { parent.focused = has }
        }
        tv.isRichText = true // attributed editing; pastes are flattened below
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        // The classic scroll-view pairing: without an unbounded maxSize the
        // text view can't grow past its initial frame, and content beyond it
        // would neither lay out nor scroll.
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                            height: CGFloat.greatestFiniteMagnitude)
        tv.usesFontPanel = false
        tv.importsGraphics = false
        tv.isAutomaticLinkDetectionEnabled = false // a link attribute we'd never serialize
        tv.applyBaseTypingAttributes()

        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? ComposerTextView else { return }
        tv.onStagePaste = onStagePaste
        tv.isEditable = !isDisabled
        if tv.baseFontSize != fontSize {
            tv.baseFontSize = fontSize
            tv.setMarkerText(text) // re-derive every run from the new base size
        }
        // Compare serialized forms: user edits round-trip exactly, so only
        // *external* sets (edit-load, clear after send, typeahead splice)
        // reparse the view. Canonicalize the target so a draft arriving as
        // `_i_` (serializes back as `*i*`) doesn't re-set on every update.
        if tv.serializedText() != serializeRuns(parseRuns(text)) {
            tv.setMarkerText(text)
        }
        tv.placeholderLabel.stringValue = placeholder
        tv.placeholderLabel.isHidden = !text.isEmpty
        // Drive first responder from the focus binding — async so we never
        // mutate responder state mid-update. Compare against the live first
        // responder so a re-assert to `true` still re-grabs focus.
        let isFirst = tv.window?.firstResponder === tv
        if focused != isFirst {
            DispatchQueue.main.async {
                guard let window = tv.window else { return }
                if focused {
                    window.makeFirstResponder(tv)
                } else if window.firstResponder === tv {
                    window.makeFirstResponder(nil)
                }
            }
        }
    }

    // Grow with the text up to nine lines (the old field's lineLimit(1...9)),
    // then scroll within. ALWAYS returns a finite, capped height — SwiftUI
    // probes with zero/unspecified/infinite proposals, and returning nil for
    // any of them marks the view as greedy: the field then swallows the whole
    // pane (the giant-composer bug).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let tv = nsView.documentView as? ComposerTextView,
              let container = tv.textContainer, let layout = tv.layoutManager else { return nil }
        // Resolve a working width: the proposal when it's a real number, else
        // whatever the view last had (a probe must still yield a finite height).
        var width = proposal.width ?? tv.bounds.width
        if !width.isFinite || width <= 0 { width = max(tv.bounds.width, 100) }
        if tv.frame.width != width { tv.setFrameSize(NSSize(width: width, height: tv.frame.height)) }
        layout.ensureLayout(for: container)
        let line = layout.defaultLineHeight(for: tv.baseFont)
        let used = layout.usedRect(for: container).height
        let height = ceil(min(max(line, used), ceil(line * 9)))
        // Width: honor a finite proposal exactly; for zero/infinite probes
        // report the working width rather than echoing the probe back.
        if let w = proposal.width, w.isFinite, w > 0 {
            return CGSize(width: w, height: height)
        }
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MacComposerField
        init(_ parent: MacComposerField) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? ComposerTextView else { return }
            parent.text = tv.serializedText()
            parent.caret?.wrappedValue = tv.serializedCaret()
            tv.placeholderLabel.isHidden = !tv.string.isEmpty
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? ComposerTextView else { return }
            parent.caret?.wrappedValue = tv.serializedCaret()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                // Desktop shouldSend: Shift/Option+Return newlines (fall through
                // to the standard insertion), plain Return accepts the typeahead
                // or sends.
                let mods = NSApp.currentEvent?.modifierFlags ?? []
                if mods.contains(.shift) || mods.contains(.option) { return false }
                if parent.onAccept() { return true }
                parent.onSend()
                return true
            case #selector(NSResponder.moveUp(_:)):
                return parent.onMoveUp()
            case #selector(NSResponder.moveDown(_:)):
                return parent.onMoveDown()
            case #selector(NSResponder.insertTab(_:)):
                return parent.onAccept()
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onEscape()
            case #selector(NSResponder.complete(_:)):
                return true // ours is the only completion UI — never the system popup
            default:
                return false
            }
        }
    }
}

// The NSTextView itself: placeholder, ⌘B/⌘I trait toggles, flattened pastes,
// and the styled-contents ↔ marker-grammar conversion (RichTextEdit.swift).
final class ComposerTextView: NSTextView {
    let placeholderLabel = NSTextField(labelWithString: "")
    var onStagePaste: ((NSPasteboard) -> Bool)?
    var onFocusChange: ((Bool) -> Void)?

    var baseFontSize: CGFloat = NSFont.systemFontSize {
        didSet {
            placeholderLabel.font = .systemFont(ofSize: baseFontSize)
            if string.isEmpty { applyBaseTypingAttributes() }
        }
    }
    // The unstyled body font every run's traits derive from. Never `font` —
    // after styled content lands, that reports the run at the caret, and
    // deriving from a bold base would bold everything.
    var baseFont: NSFont { .systemFont(ofSize: baseFontSize) }
    private var baseColor: NSColor { .labelColor }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        setUpPlaceholder()
    }
    // AppKit (unlike UIKit) does NOT build the text system for a nil container
    // — init(frame:textContainer: nil) yields a view with no textContainer, no
    // layoutManager, no textStorage: typing is dead and sizeThatFits' guards
    // bail (which read as "greedy", the composer-swallows-the-pane bug).
    // Assemble the classic TextKit stack by hand.
    convenience init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setUpPlaceholder() {
        placeholderLabel.font = .systemFont(ofSize: baseFontSize)
        placeholderLabel.textColor = .placeholderTextColor
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.maximumNumberOfLines = 1
        addSubview(placeholderLabel)
    }

    override func layout() {
        super.layout()
        placeholderLabel.frame = NSRect(x: 0, y: 0, width: bounds.width,
                                        height: placeholderLabel.intrinsicContentSize.height)
    }

    func applyBaseTypingAttributes() {
        typingAttributes = [.font: baseFont, .foregroundColor: baseColor]
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange?(true) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange?(false) }
        return ok
    }

    // ⌘B/⌘I toggle traits; ⌘U is swallowed (no underline marker — see the
    // representable's doc comment). Everything else keeps its meaning.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Key equivalents walk the VIEW hierarchy, not the responder chain —
        // and RootView keeps every opened space's pane mounted (hidden at
        // opacity 0), each with its own composer. Without the focus guard the
        // FIRST composer in the tree swallows ⌘B/⌘I and formats a hidden
        // draft, so the shortcut only ever "worked" on the top space. Only the
        // focused field may claim the key; everyone else passes it along.
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "b": toggleTrait(.bold); return true
            case "i": toggleTrait(.italic); return true
            case "u": return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // Toggle a symbolic trait over the selection (all-styled → remove, else
    // add — the standard semantics), or flip the typing style at a bare caret.
    // Selection changes go through shouldChangeText/didChangeText so undo works
    // and the delegate (→ the binding) hears about the attribute-only edit.
    private func toggleTrait(_ trait: NSFontDescriptor.SymbolicTraits) {
        let range = selectedRange()
        if range.length == 0 {
            var attrs = typingAttributes
            let font = (attrs[.font] as? NSFont) ?? baseFont
            let has = font.fontDescriptor.symbolicTraits.contains(trait)
            attrs[.font] = converted(font, trait: trait, on: !has)
            typingAttributes = attrs
            return
        }
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: nil) else { return }
        var allStyled = true
        storage.enumerateAttribute(.font, in: range) { value, _, stop in
            let font = (value as? NSFont) ?? baseFont
            if !font.fontDescriptor.symbolicTraits.contains(trait) {
                allStyled = false
                stop.pointee = true
            }
        }
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range) { value, subRange, _ in
            let font = (value as? NSFont) ?? baseFont
            storage.addAttribute(.font, value: converted(font, trait: trait, on: !allStyled), range: subRange)
        }
        storage.endEditing()
        didChangeText()
    }

    private func converted(_ font: NSFont, trait: NSFontDescriptor.SymbolicTraits, on: Bool) -> NSFont {
        var traits = font.fontDescriptor.symbolicTraits
        if on { traits.insert(trait) } else { traits.remove(trait) }
        let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    // Pastes: stage images/file URLs as uploads (the web composer's
    // paste-to-upload), and flatten any styled text to the caret's typing
    // style — isRichText would otherwise keep a web page's fonts/colors, which
    // the marker grammar can't represent. A mixed clipboard does both.
    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        let staged = onStagePaste?(pb) ?? false
        if let s = pb.string(forType: .string), !s.isEmpty {
            insertText(s, replacementRange: selectedRange())
            return
        }
        if !staged { super.pasteAsPlainText(sender) }
    }

    // ---- styled contents ↔ marker grammar (RichTextEdit.swift) ----

    // The style of the character at a UTF-16 index, as an empty-text run.
    private func styleAt(_ index: Int) -> RichRun {
        guard let storage = textStorage else { return RichRun("") }
        let attrs = storage.attributes(at: index, effectiveRange: nil)
        let traits = ((attrs[.font] as? NSFont) ?? baseFont).fontDescriptor.symbolicTraits
        let strike = ((attrs[.strikethroughStyle] as? Int) ?? 0) != 0
        return RichRun("", bold: traits.contains(.bold), italic: traits.contains(.italic),
                       strike: strike, code: traits.contains(.monoSpace))
    }

    private func runs(of a: NSAttributedString) -> [RichRun] {
        var runs: [RichRun] = []
        let str = a.string as NSString
        a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, range, _ in
            let traits = ((attrs[.font] as? NSFont) ?? baseFont).fontDescriptor.symbolicTraits
            let strike = ((attrs[.strikethroughStyle] as? Int) ?? 0) != 0
            let run = RichRun(str.substring(with: range),
                              bold: traits.contains(.bold), italic: traits.contains(.italic),
                              strike: strike, code: traits.contains(.monoSpace))
            // Coalesce: AppKit splits runs on attributes (color, kerning…) that
            // don't matter to the grammar.
            if let last = runs.last, last.sameStyle(as: run) {
                runs[runs.count - 1].text += run.text
            } else {
                runs.append(run)
            }
        }
        return runs
    }

    /// The field's contents in wire form — what the `text` binding holds.
    func serializedText() -> String {
        serializeRuns(runs(of: textStorage ?? NSAttributedString()))
    }

    /// Replace the contents from wire form (an edit-load / external set): the
    /// draft shows glyphs, not asterisks.
    func setMarkerText(_ text: String) {
        let out = NSMutableAttributedString()
        for run in parseRuns(text) {
            var traits = baseFont.fontDescriptor.symbolicTraits
            if run.bold { traits.insert(.bold) }
            if run.italic { traits.insert(.italic) }
            var font = baseFont
            if run.code {
                font = .monospacedSystemFont(ofSize: baseFont.pointSize, weight: .regular)
                if run.bold || run.italic {
                    font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits),
                                  size: 0) ?? font
                }
            } else if run.bold || run.italic {
                font = NSFont(descriptor: baseFont.fontDescriptor.withSymbolicTraits(traits),
                              size: 0) ?? font
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: baseColor]
            if run.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: run.text, attributes: attrs))
        }
        textStorage?.setAttributedString(out)
        setSelectedRange(NSRange(location: out.length, length: 0))
        // A cleared field must not inherit the last run's style into the next
        // message — reset the caret style to plain.
        if text.isEmpty { applyBaseTypingAttributes() }
    }

    /// The caret as an offset into the *serialized* text. Serializing the prefix
    /// before the caret counts every marker the caret sits after; when the caret
    /// is strictly inside a styled run, that prefix closed the run's markers
    /// behind it — characters the true position is before, so back them off.
    func serializedCaret() -> Int {
        guard let storage = textStorage else { return 0 }
        let loc = selectedRange().location
        guard loc > 0, loc <= storage.length else { return 0 }
        let prefix = storage.attributedSubstring(from: NSRange(location: 0, length: loc))
        var n = (serializeRuns(runs(of: prefix)) as NSString).length
        if loc < storage.length {
            let before = styleAt(loc - 1)
            if before.sameStyle(as: styleAt(loc)), let marker = before.marker {
                n -= (marker as NSString).length
            }
        }
        return n
    }
}
