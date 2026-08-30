import SwiftUI

// 🤖 The feed's inline status line — the transcript's twin of the reply-thread
// view's note (ReplyThreadView's `note`), and of the web's .chatapp-feed-note.
// Deliberately NOT a floating banner: mounted through .safeAreaInset it takes
// real layout space above the transcript, so it never curtains a message
// someone is reading or about to tap (the project's no-toast rule).
//
// Today it answers a jump that has to page history back for its target —
// "looking…", and when the walk can't reach it, why — so a tap on a quote card
// is never a silent no-op. It renders nothing for a nil/empty note, so callers
// can bind it straight to an optional.
public struct FeedNoteBar: View {
    private let text: String?

    public init(_ text: String?) { self.text = text }

    public var body: some View {
        if let text, !text.isEmpty {
            VStack(spacing: 0) {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider()
            }
            // A material, not a flat colour: the note sits over a scrolling
            // transcript, so it must stay legible whatever slides under it.
            .background(.bar)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(text))
        }
    }
}
