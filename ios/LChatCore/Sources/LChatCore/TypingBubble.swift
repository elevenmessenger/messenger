import SwiftUI

// 🤖 The typing indicator: a them-side bubble with three dots, shown at the
// bottom of the feed while someone's composing. The dots hold their position —
// no bounce — and a brightness wave travels across them left to right. In a
// group a small name line rides above it.
public struct TypingBubble: View {
    public let theme: ChatTheme
    /// "Eleven is typing…" — shown as a quiet label above the bubble in groups.
    public let label: String?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatFontSize) private var fontSize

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
            ZStack {
                // Invisible one-line message: same font + insets as a real text
                // bubble (MessageBubble's 9/13), so this bubble is EXACTLY one
                // message tall at every text size.
                Text(verbatim: " ")
                    .font(.system(size: fontSize))
                    .opacity(0)
                // Brightness comes from the CLOCK, not delay-staggered
                // repeatForever animations: those re-sync into lockstep on any
                // feed publish. A phase-offset sine can't drift or sync.
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    // 8pt dots, tight 4pt gaps (the web's .typing-bubble
                    // metrics): smaller dots read as an oversized, empty
                    // bubble even at the correct height.
                    HStack(spacing: 4) {
                        ForEach(0..<3, id: \.self) { i in
                            let phase = sin((t / 0.55 - Double(i) * 0.33) * .pi)
                            Circle()
                                .fill(.secondary)
                                .frame(width: 8, height: 8)
                                .opacity(0.35 + 0.6 * (phase + 1) / 2)
                        }
                    }
                }
            }
            .padding(EdgeInsets(top: 9, leading: 13, bottom: 9, trailing: 13))
            .background(theme.bubbleThem.resolved(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}
