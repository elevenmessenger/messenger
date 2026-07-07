import SwiftUI

// 🤖 The web's agentTag chip (shell.js): "AI" for an LLM-backed helper, "BOT"
// for a deterministic one, and natively also "APP" beside mini-app threads.
// muted = the quiet list variant; solid = the accent-filled picker variant.
public struct AgentBadge: View {
    public let text: String
    public var muted = true

    public init(_ text: String, muted: Bool = true) {
        self.text = text
        self.muted = muted
    }

    public var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .kerning(0.3)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(muted ? AnyShapeStyle(.primary.opacity(0.08)) : AnyShapeStyle(.tint)))
            .foregroundStyle(muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
    }
}
