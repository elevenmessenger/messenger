import SwiftUI

// 🤖 The web's typing indicator: a them-side bubble with three softly bouncing
// dots (style.css .typing-bubble), shown at the bottom of the feed while
// someone's composing. In a group a small name line rides above it.
public struct TypingBubble: View {
    public let theme: ChatTheme
    /// "Eleven is typing…" — shown as a quiet label above the bubble in groups.
    public let label: String?

    @Environment(\.colorScheme) private var scheme

    public init(theme: ChatTheme, label: String? = nil) {
        self.theme = theme
        self.label = label
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let label, !label.isEmpty {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            // Positions come from the CLOCK, not delay-staggered repeatForever
            // animations: those re-sync into a lockstep pogo whenever the row
            // re-renders (any feed publish collapses the per-dot delays). A
            // phase-offset sine can't drift or sync by construction.
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { i in
                        let phase = sin((t / 0.55 - Double(i) * 0.33) * .pi)
                        Circle()
                            .fill(.secondary)
                            .frame(width: 7, height: 7)
                            .offset(y: -1 + phase * -2)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(theme.bubbleThem.resolved(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}
