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
// Rich text: the field edits *styled* text (⌘B/⌘I and the selection callout's
// Format menu — UIKit wires both once allowsEditingTextAttributes is on), but
// the `text` binding stays a plain String holding the wire's marker form
// (**bold** / *italic* / ***both*** — RichTextEdit.swift), so send paths, slash
// commands and drafts are untouched. Display ↔ markers converts at the edges:
// serialize on every change, parse on external sets (an edit-load shows glyphs,
// not asterisks). Underline is refused — the grammar has no marker for it, and
// silently dropping it on send would be worse than not offering it.
struct ComposerField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    // Caret position as a UTF-16 offset (UIKit's native unit) — drives the
    // typeahead, which needs to know which token the caret sits in. Offsets are
    // into the *serialized* text (the binding), not the styled display text.
    var caret: Binding<Int>? = nil
    var placeholder: String = ""
    var sendOnReturn: Bool
    var onSend: () -> Void
    // A pasted image (the composer's "paste to upload") — data is JPEG.
    var onPasteImage: ((Data) -> Void)? = nil
    // Hardware-keyboard ↑ with an empty draft: edit your last message.
    var onEditLast: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> GrowingTextView {
        let tv = GrowingTextView()
        tv.onPasteImage = onPasteImage
        tv.onEditLast = onEditLast
        tv.delegate = context.coordinator
        tv.font = .preferredFont(forTextStyle: .body)
        // Live-track the system Text Size (Dynamic Type) — preferredFont only
        // sizes at creation without this.
        tv.adjustsFontForContentSizeCategory = true
        // ⌘B/⌘I toggle traits on the selection (or the typing attributes at a
        // bare caret) — UIKit provides the key commands and the Format menu.
        tv.allowsEditingTextAttributes = true
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        return tv
    }

    func updateUIView(_ tv: GrowingTextView, context: Context) {
        context.coordinator.parent = self
        // Compare serialized forms: user edits round-trip exactly (didChange set
        // the binding from this very serialization), so only *external* sets —
        // an edit-load, a clear after send — reparse the view. Canonicalize the
        // target first so a draft arriving as `_i_` (which serializes back as
        // `*i*`) doesn't re-set the view on every update.
        if tv.serializedText() != serializeRuns(parseRuns(text)) {
            tv.setMarkerText(text)
        }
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
            parent.text = tv.serializedText()
            parent.caret?.wrappedValue = tv.serializedCaret()
            tv.placeholderLabel.isHidden = !tv.text.isEmpty
        }

        func textViewDidChangeSelection(_ tv: UITextView) {
            guard let tv = tv as? GrowingTextView else { return }
            parent.caret?.wrappedValue = tv.serializedCaret()
        }

        func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange,
                      replacementText replacement: String) -> Bool {
            guard parent.sendOnReturn, replacement == "\n" else { return true }
            // Shift+Return falls through as a newline; a bare Return sends. Either
            // way we swallow the keystroke so no stray newline lands in the field.
            if (tv as? GrowingTextView)?.shiftHeld == true { return true }
            parent.onSend()
            return false
        }

        func textViewDidBeginEditing(_ tv: UITextView) {
            if !parent.focused { parent.focused = true }
        }
        func textViewDidEndEditing(_ tv: UITextView) {
            if parent.focused { parent.focused = false }
        }
    }
}

// A UITextView that reports a placeholder, caps its growth at six lines, tracks
// whether Shift is held so Shift+Return can mean "newline" while a bare Return
// sends, and converts its styled contents to/from the wire's marker grammar.
final class GrowingTextView: UITextView {
    let placeholderLabel = UILabel()
    private(set) var shiftHeld = false
    // Pasting an image stages it as an upload instead of inserting nothing —
    // text pastes are untouched, and a mixed clipboard does both.
    var onPasteImage: ((Data) -> Void)?
    // Hardware-keyboard ↑ with an empty draft (the desktop edit convention).
    var onEditLast: (() -> Void)?

    // The unstyled body font — the base every run's traits derive from. Never
    // read `font` for this: after styled content lands, `font` reports the run
    // at index 0, and deriving from a bold base would bold everything.
    private var baseFont: UIFont { .preferredFont(forTextStyle: .body) }
    private var baseColor: UIColor { textColor ?? .label }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteImage != nil,
           UIPasteboard.general.hasImages { return true }
        // No underline: the marker grammar can't carry it, and applying a style
        // that silently vanishes on send would be a lie. (Bold/italic stay.)
        if action == #selector(toggleUnderline(_:)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if pb.hasImages, let onPasteImage {
            for image in pb.images ?? [] {
                if let data = image.jpegData(compressionQuality: 0.92) { onPasteImage(data) }
            }
            if !pb.hasStrings { return } // image-only paste fully consumed
        }
        // Flatten styled pastes: allowsEditingTextAttributes would otherwise keep
        // a web page's fonts/colors, which the marker grammar can't represent.
        // insertText adopts the caret's typing attributes — pasting into a bold
        // stretch stays bold, like Messages.
        if let s = pb.string {
            insertText(s)
            delegate?.textViewDidChange?(self) // programmatic edits don't always notify
            return
        }
        super.paste(sender)
    }

    // toggleBoldface/toggleItalics change attributes without changing text, so
    // textViewDidChange never fires — but the binding must update *now*: a send
    // right after ⌘B would otherwise serialize the pre-toggle draft.
    override func toggleBoldface(_ sender: Any?) {
        super.toggleBoldface(sender)
        delegate?.textViewDidChange?(self)
    }
    override func toggleItalics(_ sender: Any?) {
        super.toggleItalics(sender)
        delegate?.textViewDidChange?(self)
    }

    // ---- styled contents ↔ marker grammar (RichTextEdit.swift) ----

    // The style of the character at a UTF-16 index, as an empty-text run.
    private func styleAt(_ index: Int) -> RichRun {
        let attrs = attributedText.attributes(at: index, effectiveRange: nil)
        let font = attrs[.font] as? UIFont
        let traits = font?.fontDescriptor.symbolicTraits ?? []
        let strike = ((attrs[.strikethroughStyle] as? Int) ?? 0) != 0
        return RichRun("", bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic),
                       strike: strike, code: traits.contains(.traitMonoSpace))
    }

    private func runs(of a: NSAttributedString) -> [RichRun] {
        var runs: [RichRun] = []
        let str = a.string as NSString
        a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, range, _ in
            let font = attrs[.font] as? UIFont
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let strike = ((attrs[.strikethroughStyle] as? Int) ?? 0) != 0
            let run = RichRun(str.substring(with: range),
                              bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic),
                              strike: strike, code: traits.contains(.traitMonoSpace))
            // Coalesce: UIKit splits runs on attributes (color, kerning…) that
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
    func serializedText() -> String { serializeRuns(runs(of: attributedText)) }

    /// Replace the contents from wire form (an edit-load / external set): the
    /// draft shows glyphs, not asterisks.
    func setMarkerText(_ text: String) {
        let out = NSMutableAttributedString()
        for run in parseRuns(text) {
            var traits = baseFont.fontDescriptor.symbolicTraits
            if run.bold { traits.insert(.traitBold) }
            if run.italic { traits.insert(.traitItalic) }
            var font = baseFont
            if run.code {
                font = .monospacedSystemFont(ofSize: baseFont.pointSize, weight: .regular)
                if run.bold || run.italic, let d = font.fontDescriptor.withSymbolicTraits(traits) {
                    font = UIFont(descriptor: d, size: 0)
                }
            } else if run.bold || run.italic, let d = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                font = UIFont(descriptor: d, size: 0)
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: baseColor]
            if run.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: run.text, attributes: attrs))
        }
        attributedText = out
        // A cleared field must not inherit the last run's style into the next
        // message — reset the caret style to plain.
        if text.isEmpty { typingAttributes = [.font: baseFont, .foregroundColor: baseColor] }
    }

    /// The caret as an offset into the *serialized* text. Serializing the prefix
    /// before the caret counts every marker the caret sits after; when the caret
    /// is strictly inside a styled run, that prefix closed the run's markers
    /// behind it — characters the true position is before, so back them off.
    func serializedCaret() -> Int {
        let loc = selectedRange.location
        guard loc > 0, loc <= attributedText.length else { return 0 }
        let prefix = attributedText.attributedSubstring(from: NSRange(location: 0, length: loc))
        var n = (serializeRuns(runs(of: prefix)) as NSString).length
        if loc < attributedText.length {
            let before = styleAt(loc - 1)
            if before.sameStyle(as: styleAt(loc)), let marker = before.marker {
                n -= (marker as NSString).length
            }
        }
        return n
    }

    private var lineHeight: CGFloat { (font ?? .preferredFont(forTextStyle: .body)).lineHeight }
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
