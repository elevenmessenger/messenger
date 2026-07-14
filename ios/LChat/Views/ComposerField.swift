import SwiftUI
import UIKit
import LChatCore

// The composer's text input. We drop to a UITextView (via a representable)
// instead of SwiftUI's TextField because we need to intercept Return *before* it
// inserts a newline: `.onKeyPress` sits above the field and the focused text
// input swallows Return first, so a SwiftUI-level handler can't make Return send.
// UITextView's `shouldChangeTextIn` delegate gates every edit — the one place the
// interception reliably wins.
//
// `sendOnReturn` follows the CLAUDE.md platform split: on the Mac a bare Return
// sends and Shift+Return inserts a newline (matching the web composer on
// desktop); on touch, Return always inserts a newline and the send button sends.
//
// Rich marks (#890 stage 2): bold/italic/code/strike style IN the box — ⌘B/⌘I
// (and the selection Format menu), ⌘E/⌘⇧X, and format-as-you-type (**bold**
// turns bold on the closing marker; Backspace right after restores the
// literal). The contract with the rest of the app:
// - The `text` binding is the DISPLAY string (exactly what's in the box, no
//   markers) — the typeahead/commands space, unchanged from the plain days.
// - The wire form is read at send via ComposerFieldController.serializedMarkdown()
//   (the LChatCore serializer twin, vector-pinned against the web).
// - Style truth is the .composerStyle attribute; fonts derive from it.
// - External binding writes mean "set literal plain text" (edit-load shows
//   markers, exactly as today) — programmatic mid-draft edits (typeahead
//   splices) go through the controller so styling and caret survive.
struct ComposerField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    // Caret position as a UTF-16 offset (UIKit's native unit) — drives the
    // typeahead, which needs to know which token the caret sits in.
    var caret: Binding<Int>? = nil
    var placeholder: String = ""
    var sendOnReturn: Bool
    // Format-as-you-type (the closing-marker rules). OFF still leaves the
    // shortcuts working — markers you type stay literal and render in the feed.
    var formatAsYouType: Bool = true
    var controller: ComposerFieldController? = nil
    var onSend: () -> Void
    // A pasted image (the composer's "paste to upload") — data is JPEG.
    var onPasteImage: ((Data) -> Void)? = nil
    // Hardware-keyboard ↑ with an empty draft: edit your last message.
    var onEditLast: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> GrowingTextView {
        let tv = GrowingTextView.makeWithComposerStack()
        tv.onPasteImage = onPasteImage
        tv.onEditLast = onEditLast
        tv.delegate = context.coordinator
        tv.font = tv.baseBodyFont
        // Live-track the system Text Size (Dynamic Type) — preferredFont only
        // sizes at creation without this (styled runs re-derive in
        // traitCollectionDidChange).
        tv.adjustsFontForContentSizeCategory = true
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        // UIKit's standard rich-editing hooks: routes ⌘B/⌘I and the selection
        // Format menu to toggleBoldface/toggleItalics, which we intercept.
        tv.allowsEditingTextAttributes = true
        tv.typingAttributes = tv.baseAttributes
        controller?.view = tv
        return tv
    }

    func updateUIView(_ tv: GrowingTextView, context: Context) {
        context.coordinator.parent = self
        controller?.view = tv
        tv.formatAsYouType = formatAsYouType
        // A plain string compare — user edits round-trip exactly, so only
        // EXTERNAL sets (edit-load, clear after send, pushback) land here,
        // and those are literal plain text by contract.
        if tv.text != text { tv.setPlainText(text) }
        tv.placeholderLabel.text = placeholder
        tv.placeholderLabel.isHidden = !text.isEmpty
        // Drive first responder from the focus binding — async so we never mutate
        // UIKit responder state in the middle of a SwiftUI update. Comparing to the
        // live isFirstResponder (not the previous binding value) means a re-assert
        // to `true` after a send-button tap still re-grabs focus.
        if focused != tv.isFirstResponder {
            DispatchQueue.main.async {
                if focused { tv.becomeFirstResponder() } else { tv.resignFirstResponder() }
            }
        }
    }

    // Grow with the text up to six lines, then let it scroll.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: GrowingTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0, width.isFinite else { return nil }
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let scroll = fit > uiView.capHeight
        if uiView.isScrollEnabled != scroll {
            DispatchQueue.main.async { uiView.isScrollEnabled = scroll }
        }
        return CGSize(width: width, height: ceil(min(fit, uiView.capHeight)))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerField
        init(_ parent: ComposerField) { self.parent = parent }

        func textViewDidChange(_ tv: UITextView) {
            guard let tv = tv as? GrowingTextView else { return }
            tv.editCounter &+= 1
            tv.normalizeCaretLine() // a joined line settles on its first char's kind
            // Format-as-you-type runs before the binding sync so what the
            // binding sees is the post-rule text. Guarded against IME
            // composition and reentrancy inside.
            if parent.formatAsYouType {
                let armed = tv.pendingRuleCheck
                tv.maybeApplyInlineRule()
                if armed { _ = tv.maybeApplyBlockTrigger() }
            }
            tv.setNeedsDisplay() // adornments (numbers especially) track edits
            // Kept SYNCHRONOUS on purpose. This fires only for user-driven edits
            // (a programmatic `tv.text` set does NOT call it), so it never runs
            // inside a SwiftUI view update — no "modifying state during update".
            // And the text write MUST stay sync: deferring it would open a
            // runloop window where tv.text and the binding disagree, and an
            // unrelated re-render landing there (socket/presence churn) would let
            // updateUIView clobber the just-typed character.
            parent.text = tv.text
            parent.caret?.wrappedValue = tv.selectedRange.location
            tv.refreshPlaceholderForKind()
        }

        func textViewDidChangeSelection(_ tv: UITextView) {
            // This DOES fire synchronously when updateUIView sets `tv.text` (a
            // programmatic text change moves the selection), so writing the caret
            // binding here lands mid-view-update — undefined behaviour
            // ("Modifying state during view update"). Defer it to the next
            // runloop, the same async idiom the first-responder wiring uses.
            let caret = tv.selectedRange.location
            DispatchQueue.main.async { self.parent.caret?.wrappedValue = caret }
        }

        func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange,
                      replacementText replacement: String) -> Bool {
            guard let growing = tv as? GrowingTextView else { return true }
            // Backspace immediately after a format rule fired restores the
            // literal text instead of deleting styled content (the web's
            // undoInputRule-on-Backspace parity).
            if replacement.isEmpty, range.length > 0,
               growing.ruleUndoStamp == growing.editCounter, tv.undoManager?.canUndo == true {
                tv.undoManager?.undo()
                return false
            }
            if replacement == "\n" {
                // Desktop: Shift+Return falls through structurally; a bare
                // Return sends — EXCEPT inside a code fence, the one context
                // that explicitly means multi-line content (the web's
                // inCodeBlock gate). Touch Return is always structural: a new
                // list item (an empty item exits), a quote line continues, a
                // fence newline, else a plain break. Typed "\n"s carry the
                // LINE KIND (blocks extend) but PLAIN inline style — the
                // marked-break contract.
                if parent.sendOnReturn, !growing.shiftHeld, !growing.inCodeBlock() {
                    parent.onSend()
                    return false
                }
                growing.insertStructuralNewline()
                return false
            }

            // Arm the format-as-you-type check: rules fire on single typed
            // characters only (never pastes, never IME composition).
            growing.pendingRuleCheck =
                range.length == 0 && replacement.count == 1 && tv.markedTextRange == nil
            return true
        }

        func textViewDidBeginEditing(_ tv: UITextView) {
            if !parent.focused { parent.focused = true }
        }
        func textViewDidEndEditing(_ tv: UITextView) {
            if parent.focused { parent.focused = false }
        }
    }
}

// Programmatic access to the live field for edits that must not disturb
// styling or the caret: typeahead splices go through insertText (undo,
// delegate flow and caret placement all behave), never a binding rewrite.
// serializedMarkdown() is the wire form read at send — the getMarkdown to
// the binding's getText, exactly the web facade's split.
@MainActor
final class ComposerFieldController {
    weak var view: GrowingTextView?

    func insert(_ text: String, replacingUTF16 range: NSRange?) {
        guard let tv = view else { return }
        if let range { tv.selectedRange = range } // typing attrs follow the position
        tv.insertText(text)
    }

    func serializedMarkdown() -> String {
        guard let tv = view else { return "" }
        return composerMarkdown(of: tv.attributedText ?? NSAttributedString())
    }

    func focus() {
        view?.becomeFirstResponder()
    }
}

// A UITextView that reports a placeholder, caps its growth at six lines,
// tracks Shift for the Return split, and owns the rich-mark machinery:
// .composerStyle is the truth, fonts derive from it.
final class GrowingTextView: UITextView {
    let placeholderLabel = UILabel()
    private(set) var shiftHeld = false
    var formatAsYouType = true
    // Pasting an image stages it as an upload instead of inserting nothing —
    // text pastes are untouched, and a mixed clipboard does both.
    var onPasteImage: ((Data) -> Void)?
    // Hardware-keyboard ↑ with an empty draft (the desktop edit convention).
    var onEditLast: (() -> Void)?
    // Format-as-you-type bookkeeping (see Coordinator + maybeApplyInlineRule).
    var pendingRuleCheck = false
    var editCounter: UInt64 = 0
    var ruleUndoStamp: UInt64 = .max
    private var applyingRule = false

    // The unstyled body font every run's rendering derives from. Never read
    // `font` for metrics — after styled content lands it reports the run at
    // the caret (a bold/mono base would warp the cap and placeholder).
    private(set) var baseBodyFont: UIFont = .preferredFont(forTextStyle: .body)

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseBodyFont, .foregroundColor: UIColor.label]
    }

    // Rendering attributes derived from the semantic style — the ONLY place
    // style becomes fonts. Code is monospaced on a quiet fill (the web
    // composer's chip, at field scale); strike is a strikethrough line.
    func renderingAttributes(for style: InlineStyle) -> [NSAttributedString.Key: Any] {
        var attrs = baseAttributes
        guard !style.isPlain else { return attrs }
        attrs[.composerStyle] = ComposerStyleAttr(style)
        if style.code {
            attrs[.font] = UIFont.monospacedSystemFont(ofSize: baseBodyFont.pointSize * 0.92, weight: .regular)
            attrs[.backgroundColor] = UIColor.secondarySystemFill
            return attrs
        }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if style.bold { traits.insert(.traitBold) }
        if style.italic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let d = baseBodyFont.fontDescriptor.withSymbolicTraits(traits) {
            attrs[.font] = UIFont(descriptor: d, size: baseBodyFont.pointSize)
        }
        if style.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return attrs
    }

    private func styleAtCaret() -> InlineStyle {
        (typingAttributes[.composerStyle] as? ComposerStyleAttr)?.style ?? .plain
    }

    // ---- external sets + newline contract ----

    /// An external set (edit-load, clear, pushback): literal plain text,
    /// caret at the end, typing style reset, history dropped (a cleared
    /// draft mustn't ⌘Z a sent message back).
    func setPlainText(_ s: String) {
        attributedText = NSAttributedString(string: s, attributes: baseAttributes)
        selectedRange = NSRange(location: (s as NSString).length, length: 0)
        typingAttributes = baseAttributes
        undoManager?.removeAllActions()
        placeholderLabel.isHidden = !s.isEmpty
    }

    /// A typed newline: the "\n" itself is plain (marked-break contract), the
    /// typing style around it survives so the next line continues the mark.
    func insertPlainNewline() {
        let saved = typingAttributes
        typingAttributes = baseAttributes
        insertText("\n")
        typingAttributes = saved
    }

    // ---- mark toggles (⌘B/⌘I via UIKit's standard routing, ⌘E/⌘⇧X ours) ----

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        commands.append(UIKeyCommand(input: "e", modifierFlags: .command,
                                     action: #selector(toggleCodeMark)))
        let strike = UIKeyCommand(input: "x", modifierFlags: [.command, .shift],
                                  action: #selector(toggleStrikeMark))
        commands.append(strike)
        // The web composer's block shortcuts (Slack-style).
        commands.append(UIKeyCommand(input: "7", modifierFlags: [.command, .shift],
                                     action: #selector(toggleOrderedLine)))
        commands.append(UIKeyCommand(input: "8", modifierFlags: [.command, .shift],
                                     action: #selector(toggleBulletLine)))
        commands.append(UIKeyCommand(input: "9", modifierFlags: [.command, .shift],
                                     action: #selector(toggleQuoteLine)))
        return commands
    }

    @objc private func toggleOrderedLine() { toggleLineKind(.ordered(1)) }
    @objc private func toggleBulletLine() { toggleLineKind(.bullet) }
    @objc private func toggleQuoteLine() { toggleLineKind(.quote) }

    private func toggleLineKind(_ kind: LineKind) {
        let same: Bool
        switch (lineKindAtCaret(), kind) {
        case (.bullet, .bullet), (.quote, .quote), (.ordered, .ordered): same = true
        default: same = false
        }
        setKindForCaretLine(same ? .paragraph : kind)
    }

    override func toggleBoldface(_ sender: Any?) { toggle(\.bold) }
    override func toggleItalics(_ sender: Any?) { toggle(\.italic) }
    @objc private func toggleCodeMark() { toggle(\.code) }
    @objc private func toggleStrikeMark() { toggle(\.strike) }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // No underline: the wire grammar has no marker for it, and a style
        // that silently vanishes on send would be a lie.
        if action == #selector(toggleUnderline(_:)) { return false }
        if action == #selector(paste(_:)), onPasteImage != nil,
           UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    private func flipped(_ style: InlineStyle, _ key: WritableKeyPath<InlineStyle, Bool>, to on: Bool) -> InlineStyle {
        var out = style
        out[keyPath: key] = on
        // Code is exclusive both ways, like the web schema.
        if key == \.code, on { out.bold = false; out.italic = false; out.strike = false }
        if key != \.code, on { out.code = false }
        return out
    }

    private func toggle(_ key: WritableKeyPath<InlineStyle, Bool>) {
        let range = selectedRange
        if range.length == 0 {
            // Bare caret: flip the typing style — the next characters wear it.
            let style = flipped(styleAtCaret(), key, to: !styleAtCaret()[keyPath: key])
            typingAttributes = renderingAttributes(for: style)
            return
        }
        guard let storage = textStorage as NSTextStorage? else { return }
        // Standard toggle semantics: all-styled → remove, else add.
        var allStyled = true
        storage.enumerateAttribute(.composerStyle, in: range) { value, _, stop in
            let style = (value as? ComposerStyleAttr)?.style ?? .plain
            if !style[keyPath: key] { allStyled = false; stop.pointee = true }
        }
        let before = storage.attributedSubstring(from: range)
        undoManager?.registerUndo(withTarget: self) { tv in
            tv.textStorage.replaceCharacters(in: range, with: before)
            tv.delegate?.textViewDidChange?(tv)
        }
        storage.beginEditing()
        storage.enumerateAttribute(.composerStyle, in: range) { value, subRange, _ in
            let style = (value as? ComposerStyleAttr)?.style ?? .plain
            let flippedStyle = flipped(style, key, to: !allStyled)
            storage.setAttributes(renderingAttributes(for: flippedStyle), range: subRange)
        }
        storage.endEditing()
        // Attribute-only edits don't fire textViewDidChange — poke the
        // delegate or a send right after ⌘B serializes the pre-toggle draft
        // (the attempt-one trap, kept fixed).
        delegate?.textViewDidChange?(self)
    }

    // ---- format-as-you-type ----

    // Called from textViewDidChange after a single typed character: if the
    // text up to the caret completes an inline rule (**b**, *i*, `c`, ~s~ —
    // ComposerRules, drift-gated against the web), swap the marker span for
    // the styled content. One Backspace (or ⌘Z) restores the literal.
    func maybeApplyInlineRule() {
        guard pendingRuleCheck, !applyingRule, markedTextRange == nil, !inCodeBlock() else {
            pendingRuleCheck = false
            return
        }
        pendingRuleCheck = false
        let caret = selectedRange.location
        guard selectedRange.length == 0, caret > 0 else { return }
        let ns = text as NSString
        let lineStart = ns.range(of: "\n", options: .backwards,
                                 range: NSRange(location: 0, length: caret)).upperBound
        let lineRange = NSRange(location: lineStart == NSNotFound ? 0 : lineStart,
                                length: caret - (lineStart == NSNotFound ? 0 : lineStart))
        guard lineRange.length > 0 else { return }
        guard let hit = inlineCompletion(lineUpToCaret: ns.substring(with: lineRange)) else { return }
        let absolute = NSRange(location: lineRange.location + hit.replaceRange.lowerBound,
                               length: hit.replaceRange.upperBound - hit.replaceRange.lowerBound)
        // Never inside a code run (the web's rangeHasMark(code) guard).
        var touchesCode = false
        textStorage.enumerateAttribute(.composerStyle, in: absolute) { value, _, stop in
            if ((value as? ComposerStyleAttr)?.style.code ?? false) { touchesCode = true; stop.pointee = true }
        }
        guard !touchesCode else { return }
        var style = InlineStyle()
        switch hit.mark {
        case .bold: style.bold = true
        case .italic: style.italic = true
        case .code: style.code = true
        case .strike: style.strike = true
        }
        applyingRule = true
        let before = textStorage.attributedSubstring(from: absolute)
        let beforeCaret = caret
        undoManager?.registerUndo(withTarget: self) { tv in
            let restored = NSRange(location: absolute.location, length: (hit.content as NSString).length)
            tv.textStorage.replaceCharacters(in: restored, with: before)
            tv.selectedRange = NSRange(location: beforeCaret, length: 0)
            tv.typingAttributes = tv.baseAttributes
            tv.delegate?.textViewDidChange?(tv)
        }
        textStorage.replaceCharacters(
            in: absolute,
            with: NSAttributedString(string: hit.content, attributes: renderingAttributes(for: style)))
        selectedRange = NSRange(location: absolute.location + (hit.content as NSString).length, length: 0)
        // The web's removeStoredMark: the next keystroke types unstyled.
        typingAttributes = baseAttributes
        applyingRule = false
        delegate?.textViewDidChange?(self)
        // Stamped AFTER the poke — it increments editCounter, and the
        // Backspace-undo check compares against the post-poke value.
        ruleUndoStamp = editCounter
    }

    // ---- paste ----

    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if pb.hasImages, let onPasteImage {
            for image in pb.images ?? [] {
                if let data = image.jpegData(compressionQuality: 0.92) { onPasteImage(data) }
            }
            if !pb.hasStrings { return } // image-only paste fully consumed
        }
        // Text pastes flatten to the caret's typing style (a web page's fonts
        // and colors have no wire form), with the web composer's guards: past
        // 1MB the paste is refused — attach a file instead.
        if let s = pb.string, !s.isEmpty {
            if s.utf16.count > 1_000_000 { return }
            insertText(s)
            return
        }
        super.paste(sender)
    }

    // ---- metrics / chrome (base font, never the caret run's) ----

    private var lineHeight: CGFloat { baseBodyFont.lineHeight }
    var capHeight: CGFloat { ceil(lineHeight * 6) }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 1
        addSubview(placeholderLabel)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholderLabel.frame = CGRect(x: 0, y: 0, width: bounds.width, height: lineHeight)
    }

    override func draw(_ rect: CGRect) {
        super.draw(rect)
        guard textStorage.length == 0,
              let kind = (typingAttributes[.composerLineKind] as? ComposerLineKindAttr)?.kind else { return }
        let frag = CGRect(x: 0, y: 0, width: bounds.width, height: lineHeight)
        guard let layout = layoutManager as? ComposerLayoutManager else { return }
        switch kind {
        case .bullet: layout.draw(marker: "•", in: frag)
        case .ordered(let n): layout.draw(marker: "\(n).", in: frag)
        case .quote:
            let bar = UIBezierPath(roundedRect: CGRect(x: 6, y: 1, width: 3, height: frag.height - 2), cornerRadius: 1.5)
            UIColor.label.withAlphaComponent(0.35).setFill()
            bar.fill()
        case .fence:
            let box = UIBezierPath(roundedRect: CGRect(x: 2, y: 0, width: frag.width - 4, height: frag.height), cornerRadius: 3)
            UIColor.label.withAlphaComponent(0.08).setFill()
            box.fill()
        case .paragraph:
            break
        }
    }

    // Dynamic Type: refresh the base font and re-derive every styled run from
    // its semantic attribute (the reason fonts are never the style truth).
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        baseBodyFont = .preferredFont(forTextStyle: .body)
        let full = NSRange(location: 0, length: textStorage.length)
        textStorage.beginEditing()
        textStorage.enumerateAttribute(.composerStyle, in: full) { value, range, _ in
            let style = (value as? ComposerStyleAttr)?.style ?? .plain
            textStorage.setAttributes(renderingAttributes(for: style), range: range)
        }
        textStorage.endEditing()
        typingAttributes = renderingAttributes(for: styleAtCaret())
    }

    // Backspace at a block line's start lifts it back to a paragraph (a
    // fence's first line dissolves the fence) — overridden here because at
    // the DOCUMENT start there is nothing to delete, so shouldChangeTextIn
    // never fires and the lift would be unreachable (the undeletable-bullet
    // bug).
    override func deleteBackward() {
        if liftAtLineStartIfNeeded() { return }
        super.deleteBackward()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if let mods = presses.first?.key?.modifierFlags { shiftHeld = mods.contains(.shift) }
        if presses.first?.key?.keyCode == .keyboardUpArrow, text.isEmpty, let onEditLast {
            onEditLast()
            return
        }
        super.pressesBegan(presses, with: event)
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        shiftHeld = false
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        shiftHeld = false
        super.pressesCancelled(presses, with: event)
    }
}

// MARK: - Blocks (#890 stage 3)

// Draws what the storage deliberately doesn't contain: bullets and numbers in
// the 24pt gutter, quote bars, and the quiet box behind fence lines. Markers
// never being characters is what keeps the caret math, copy behaviour and the
// typeahead space trivially correct — the cost is this layout manager.
final class ComposerLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage else { return }
        let ns = storage.string as NSString
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        var pos = charRange.location
        while pos < NSMaxRange(charRange) || (pos == 0 && charRange.length == 0) {
            let lineRange = ns.lineRange(for: NSRange(location: min(pos, max(0, ns.length - 1)), length: 0))
            defer { pos = max(NSMaxRange(lineRange), pos + 1) }
            guard lineRange.length > 0 || ns.length == 0 else { continue }
            let probe = min(lineRange.location, max(0, storage.length - 1))
            guard storage.length > 0,
                  let kind = (storage.attribute(.composerLineKind, at: probe, effectiveRange: nil) as? ComposerLineKindAttr)?.kind
            else { continue }
            let glyphs = glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
            var fragRect = lineFragmentRect(forGlyphAt: min(glyphs.location, max(0, numberOfGlyphs - 1)), effectiveRange: nil)
            fragRect.origin.x += origin.x
            fragRect.origin.y += origin.y
            switch kind {
            case .bullet:
                draw(marker: "•", in: fragRect)
            case .ordered:
                draw(marker: "\(orderedNumber(forLineAt: lineRange.location, in: storage, ns: ns)).", in: fragRect)
            case .quote:
                let bar = UIBezierPath(roundedRect: CGRect(x: fragRect.minX + 6, y: fragRect.minY + 1,
                                                           width: 3, height: fragRect.height - 2), cornerRadius: 1.5)
                UIColor.label.withAlphaComponent(0.35).setFill()
                bar.fill()
            case .fence:
                let box = UIBezierPath(roundedRect: CGRect(x: fragRect.minX + 2, y: fragRect.minY,
                                                           width: fragRect.width - 4, height: fragRect.height),
                                       cornerRadius: 3)
                UIColor.label.withAlphaComponent(0.08).setFill()
                box.fill()
            case .paragraph:
                break
            }
        }
        if storage.length > 0, ns.hasSuffix("\n"),
           let attr = storage.attribute(.composerLineKind, at: storage.length - 1, effectiveRange: nil) as? ComposerLineKindAttr {
            var rect = extraLineFragmentRect
            rect.origin.x += origin.x
            rect.origin.y += origin.y
            switch attr.kind {
            case .bullet:
                draw(marker: "•", in: rect)
            case .ordered:
                let prevLine = ns.lineRange(for: NSRange(location: ns.length - 1, length: 0))
                draw(marker: "\(orderedNumber(forLineAt: prevLine.location, in: storage, ns: ns) + 1).", in: rect)
            case .quote:
                let bar = UIBezierPath(roundedRect: CGRect(x: rect.minX + 6, y: rect.minY + 1,
                                                           width: 3, height: rect.height - 2), cornerRadius: 1.5)
                UIColor.label.withAlphaComponent(0.35).setFill()
                bar.fill()
            case .fence:
                let box = UIBezierPath(roundedRect: CGRect(x: rect.minX + 2, y: rect.minY,
                                                           width: rect.width - 4, height: rect.height), cornerRadius: 3)
                UIColor.label.withAlphaComponent(0.08).setFill()
                box.fill()
            case .paragraph:
                break
            }
        }
    }

    func draw(marker: String, in fragRect: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.preferredFont(forTextStyle: .body),
            .foregroundColor: UIColor.secondaryLabel,
        ]
        let size = (marker as NSString).size(withAttributes: attrs)
        // Right-aligned in the gutter, just left of the 24pt indent.
        (marker as NSString).draw(at: CGPoint(x: fragRect.minX + 20 - size.width,
                                              y: fragRect.minY + (fragRect.height - size.height) / 2),
                                  withAttributes: attrs)
    }

    // Numbers are derived, never stored: the run's first line's start plus the
    // item's position within its contiguous ordered run — renumbering on
    // insert/delete is just a redraw.
    private func orderedNumber(forLineAt location: Int, in storage: NSTextStorage, ns: NSString) -> Int {
        guard storage.length > 0 else { return 1 }
        var start = 1
        var stepsBack = 0
        var lineStart = location
        while true {
            let probe = min(lineStart, storage.length - 1)
            guard let attr = storage.attribute(.composerLineKind, at: probe, effectiveRange: nil) as? ComposerLineKindAttr,
                  case .ordered(let n) = attr.kind else { break }
            start = n
            guard lineStart > 0 else { break }
            let prevLine = ns.lineRange(for: NSRange(location: lineStart - 1, length: 0))
            guard prevLine.location < lineStart,
                  let prevAttr = storage.attribute(.composerLineKind, at: min(prevLine.location, storage.length - 1), effectiveRange: nil) as? ComposerLineKindAttr,
                  case .ordered = prevAttr.kind else { break }
            stepsBack += 1
            lineStart = prevLine.location
        }
        return start + stepsBack
    }
}

// The block half of the field: line kinds live in .composerLineKind (spanning
// each line incl. its "\n"), rendering derives from them (indent via
// paragraph style, adornments drawn by ComposerLayoutManager), and the
// Enter/Backspace matrix + "- "/"1. "/"> "/``` triggers mirror the web
// composer exactly.
extension GrowingTextView {
    // The explicit TextKit-1 stack: deterministic layout-manager drawing (a
    // plain UITextView() on iOS 17 boots TextKit 2, where accessing
    // `layoutManager` downgrades mid-flight — build the classic stack up
    // front instead).
    static func makeWithComposerStack() -> GrowingTextView {
        let storage = NSTextStorage()
        let layout = ComposerLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        return GrowingTextView(frame: .zero, textContainer: container)
    }

    // ---- kind queries + mutations ----

    func lineKind(at location: Int) -> LineKind {
        guard textStorage.length > 0 else { return .paragraph }
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: min(location, ns.length), length: 0))
        let probe = min(line.location, textStorage.length - 1)
        return (textStorage.attribute(.composerLineKind, at: probe, effectiveRange: nil) as? ComposerLineKindAttr)?.kind ?? .paragraph
    }

    func lineKindAtCaret() -> LineKind { lineKind(at: selectedRange.location) }

    var caretLineIsEmpty: Bool {
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: min(selectedRange.location, ns.length), length: 0))
        return ns.substring(with: line).trimmingCharacters(in: .newlines).isEmpty
    }

    func inCodeBlock() -> Bool {
        if case .fence = lineKindAtCaret() { return true }
        return false
    }

    private func paragraphStyle(for kind: LineKind) -> NSParagraphStyle? {
        switch kind {
        case .bullet, .ordered, .quote:
            let style = NSMutableParagraphStyle()
            style.headIndent = 24
            style.firstLineHeadIndent = 24
            return style
        case .fence:
            let style = NSMutableParagraphStyle()
            style.headIndent = 8
            style.firstLineHeadIndent = 8
            return style
        case .paragraph:
            return nil
        }
    }

    /// Stamp a kind over the caret's whole line (incl. its "\n"), with undo
    /// and the attribute-only delegate poke. Fences get mono + no inline
    /// marks (code_block has marks:"" on the web schema too).
    func setKindForCaretLine(_ kind: LineKind) {
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: min(selectedRange.location, ns.length), length: 0))
        setKind(kind, over: line)
    }

    func setKind(_ kind: LineKind, over lineRange: NSRange) {
        let range = NSRange(location: lineRange.location,
                            length: max(0, min(lineRange.length, textStorage.length - lineRange.location)))
        if range.length > 0 {
            let before = textStorage.attributedSubstring(from: range)
            undoManager?.registerUndo(withTarget: self) { tv in
                tv.textStorage.replaceCharacters(in: range, with: before)
                tv.delegate?.textViewDidChange?(tv)
            }
        }
        textStorage.beginEditing()
        if kind == .paragraph {
            textStorage.removeAttribute(.composerLineKind, range: range)
            textStorage.removeAttribute(.paragraphStyle, range: range)
        } else {
            textStorage.addAttribute(.composerLineKind, value: ComposerLineKindAttr(kind), range: range)
            if let style = paragraphStyle(for: kind) {
                textStorage.addAttribute(.paragraphStyle, value: style, range: range)
            }
            if case .fence = kind {
                textStorage.removeAttribute(.composerStyle, range: range)
                textStorage.removeAttribute(.strikethroughStyle, range: range)
                textStorage.addAttribute(.font, value: UIFont.monospacedSystemFont(ofSize: baseBodyFont.pointSize * 0.92, weight: .regular), range: range)
            }
        }
        textStorage.endEditing()
        // Typed text on this line inherits the kind through typingAttributes.
        var attrs = typingAttributes
        if kind == .paragraph {
            attrs[.composerLineKind] = nil
            attrs[.paragraphStyle] = nil
            attrs[.font] = baseBodyFont
        } else {
            attrs[.composerLineKind] = ComposerLineKindAttr(kind)
            if let style = paragraphStyle(for: kind) { attrs[.paragraphStyle] = style }
            if case .fence = kind {
                attrs[.composerStyle] = nil
                attrs[.font] = UIFont.monospacedSystemFont(ofSize: baseBodyFont.pointSize * 0.92, weight: .regular)
            }
        }
        typingAttributes = attrs
        refreshPlaceholderForKind()
        setNeedsDisplay()
        delegate?.textViewDidChange?(self)
    }

    func refreshPlaceholderForKind() {
        let kinded = (typingAttributes[.composerLineKind] as? ComposerLineKindAttr)?.kind ?? .paragraph
        placeholderLabel.isHidden = !text.isEmpty || kinded != .paragraph
    }

    // ---- the Enter matrix (structural newlines) ----

    /// Touch Return / Shift+Return: new list item (an EMPTY item exits the
    /// list), a quote line continues the quote, a fence gets a plain newline
    /// inside, a paragraph gets a plain break. The "\n" itself carries the
    /// line kind (so the block extends) but PLAIN inline style — the
    /// marked-break contract.
    func insertStructuralNewline() {
        let kind = lineKindAtCaret()
        switch kind {
        case .bullet, .ordered:
            if caretLineIsEmpty {
                setKindForCaretLine(.paragraph) // empty item exits the list
                return
            }
            fallthrough
        case .quote, .fence:
            let saved = typingAttributes
            var attrs = baseAttributes
            attrs[.composerLineKind] = ComposerLineKindAttr(kind)
            if let style = paragraphStyle(for: kind) { attrs[.paragraphStyle] = style }
            typingAttributes = attrs
            insertText("\n")
            typingAttributes = saved
        case .paragraph:
            insertPlainNewline()
        }
    }

    /// Backspace at a block line's start lifts it back to a paragraph — a
    /// fence's FIRST line dissolves the whole fence. Returns whether consumed.
    func liftAtLineStartIfNeeded() -> Bool {
        let caret = selectedRange.location
        guard selectedRange.length == 0, caret > 0 || textStorage.length > 0 else { return false }
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: min(caret, ns.length), length: 0))
        guard caret == line.location else { return false }
        let kind = lineKind(at: caret)
        switch kind {
        case .paragraph:
            return false
        case .fence:
            // Whole contiguous fence run → paragraphs.
            var start = line.location
            while start > 0 {
                let prev = ns.lineRange(for: NSRange(location: start - 1, length: 0))
                guard case .fence = lineKind(at: prev.location) else { break }
                start = prev.location
            }
            var end = NSMaxRange(line)
            while end < ns.length {
                guard case .fence = lineKind(at: end) else { break }
                end = NSMaxRange(ns.lineRange(for: NSRange(location: end, length: 0)))
            }
            if line.location == start {
                let run = NSRange(location: start, length: end - start)
                setKind(.paragraph, over: run)
                textStorage.addAttribute(.font, value: baseBodyFont, range: NSRange(location: run.location, length: min(run.length, textStorage.length - run.location)))
                return true
            }
            return false
        default:
            setKindForCaretLine(.paragraph)
            return true
        }
    }

    /// A deletion can join two lines of different kinds — the joined line
    /// settles on its FIRST character's kind (the web's join behaviour),
    /// quietly (no undo entry: it's part of the same edit).
    func normalizeCaretLine() {
        guard textStorage.length > 0 else { return }
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: min(selectedRange.location, ns.length), length: 0))
        guard line.length > 0 else { return }
        let range = NSRange(location: line.location, length: min(line.length, textStorage.length - line.location))
        let kind = (textStorage.attribute(.composerLineKind, at: range.location, effectiveRange: nil) as? ComposerLineKindAttr)?.kind ?? .paragraph
        var mixed = false
        textStorage.enumerateAttribute(.composerLineKind, in: range) { value, _, stop in
            let k = (value as? ComposerLineKindAttr)?.kind ?? .paragraph
            if k != kind { mixed = true; stop.pointee = true }
        }
        guard mixed else { return }
        textStorage.beginEditing()
        if kind == .paragraph {
            textStorage.removeAttribute(.composerLineKind, range: range)
            textStorage.removeAttribute(.paragraphStyle, range: range)
        } else {
            textStorage.addAttribute(.composerLineKind, value: ComposerLineKindAttr(kind), range: range)
            if let style = paragraphStyle(for: kind) {
                textStorage.addAttribute(.paragraphStyle, value: style, range: range)
            }
        }
        textStorage.endEditing()
    }

    // ---- "- " / "1. " / "> " / ``` triggers ----

    func maybeApplyBlockTrigger() -> Bool {
        guard lineKindAtCaret() == .paragraph, selectedRange.length == 0 else { return false }
        let caret = selectedRange.location
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: min(caret, ns.length), length: 0))
        let upToCaret = NSRange(location: line.location, length: caret - line.location)
        guard upToCaret.length > 0,
              let trigger = blockTrigger(lineUpToCaret: ns.substring(with: upToCaret)) else { return false }
        let kind: LineKind
        switch trigger {
        case .bullet: kind = .bullet
        case .ordered(let start): kind = .ordered(start)
        case .quote: kind = .quote
        case .fence: kind = .fence(lang: "")
        }
        // Delete the typed prefix, then stamp the (now shorter) line.
        textStorage.replaceCharacters(in: upToCaret, with: "")
        selectedRange = NSRange(location: line.location, length: 0)
        setKindForCaretLine(kind)
        ruleUndoStamp = editCounter
        setNeedsDisplay()
        return true
    }
}
