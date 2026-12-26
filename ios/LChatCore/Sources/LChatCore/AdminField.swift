import SwiftUI

// 🤖 Something to write in, on Admin's pages: what it's for above it, always, and
// a line about it underneath when there's one.
struct AdminField<Key: Hashable>: View {
    enum Kind { case words, name, email, code, number }
    let label: String
    @Binding var text: String
    let focus: FocusState<Key?>.Binding
    let key: Key
    var prompt = ""
    var hint = ""
    var kind = Kind.words
    /// More than one line, from this many to this many.
    var lines: ClosedRange<Int>?
    var done: () -> Void = {}

    init(_ label: String, text: Binding<String>, focus: FocusState<Key?>.Binding, as key: Key, prompt: String = "", hint: String = "",
         kind: Kind = .words, lines: ClosedRange<Int>? = nil, done: @escaping () -> Void = {}) {
        (self.label, _text, self.focus, self.key) = (label, text, focus, key)
        (self.prompt, self.hint, self.kind, self.lines, self.done) = (prompt, hint, kind, lines, done)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.quiet).accessibilityHidden(true)
            Group {
                if let lines {
                    TextField(label, text: $text, prompt: Text(prompt).foregroundStyle(.quiet), axis: .vertical).lineLimit(lines)
                } else {
                    TextField(label, text: $text, prompt: Text(prompt).foregroundStyle(.quiet)).onSubmit(done)
                }
            }
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .font(kind == .code ? .body.monospaced() : .body)
            .focused(focus, equals: key)
            #if os(iOS)
            .accessibilityLabel(label) // the Mac reads the field's own
            .keyboardType(kind == .email ? .emailAddress : kind == .code ? .asciiCapable : kind == .number ? .decimalPad : .default)
            .textInputAutocapitalization(kind == .words ? .sentences : kind == .name ? .words : .never)
            .submitLabel(.done)
            #endif
            .autocorrectionDisabled(![.words, .name].contains(kind))
            .accessibilityHint(hint)
            if !hint.isEmpty { Text(hint).font(.footnote).foregroundStyle(.quiet).accessibilityHidden(true) }
        }
        .contentShape(Rectangle())
        .onTapGesture { focus.wrappedValue = key }
    }
}
