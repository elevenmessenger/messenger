import SwiftUI

// 🤖 The web's typing indicator: a them-side bubble with three softly bouncing
// dots (style.css .typing-bubble), shown at the bottom of the feed while
// someone's composing. In a group a small name line rides above it.
public struct TypingBubble: View {
    public let theme: ChatTheme
    /// "Eleven is typing…" — shown as a quiet label above the bubble in groups.
    public let label: String?

    @Environment(\.colorScheme) private var scheme
    @State private var bouncing = false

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
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(.secondary)
                        .frame(width: 7, height: 7)
                        .offset(y: bouncing ? -3 : 1)
                        .animation(.easeInOut(duration: 0.55)
                            .repeatForever(autoreverses: true)
                            .delay(Double(i) * 0.18), value: bouncing)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(theme.bubbleThem.resolved(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .onAppear { bouncing = true }
    }
}
