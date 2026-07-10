import SwiftUI
import UIKit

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
struct ComposerField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    // Caret position as a UTF-16 offset (UIKit's native unit) — drives the
    // typeahead, which needs to know which token the caret sits in.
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
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        return tv
    }

    func updateUIView(_ tv: GrowingTextView, context: Context) {
        context.coordinator.parent = self
        if tv.text != text { tv.text = text }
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
            // Kept SYNCHRONOUS on purpose. This fires only for user-driven edits
            // (a programmatic `tv.text` set does NOT call it), so it never runs
            // inside a SwiftUI view update — no "modifying state during update".
            // And the text write MUST stay sync: deferring it would open a
            // runloop window where tv.text and the binding disagree, and an
            // unrelated re-render landing there (socket/presence churn) would let
            // updateUIView clobber the just-typed character.
            parent.text = tv.text
            parent.caret?.wrappedValue = tv.selectedRange.location
            (tv as? GrowingTextView)?.placeholderLabel.isHidden = !tv.text.isEmpty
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

// A UITextView that reports a placeholder, caps its growth at six lines, and
// tracks whether Shift is held so Shift+Return can mean "newline" while a bare
// Return sends.
final class GrowingTextView: UITextView {
    let placeholderLabel = UILabel()
    private(set) var shiftHeld = false
    // Pasting an image stages it as an upload instead of inserting nothing —
    // text pastes are untouched, and a mixed clipboard does both.
    var onPasteImage: ((Data) -> Void)?
    // Hardware-keyboard ↑ with an empty draft (the desktop edit convention).
    var onEditLast: (() -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteImage != nil,
           UIPasteboard.general.hasImages { return true }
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
        super.paste(sender)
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
