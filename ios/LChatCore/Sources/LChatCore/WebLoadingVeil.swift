import SwiftUI

// 🤖 The veil a webview surface wears while its page boots — an opaque,
// theme-matched pane with a quiet spinner, so a loading app reads as
// "loading" instead of a blank white rectangle. Hosts overlay it until the
// page posts {ready:true} (shell.js bootEmbed) or navigation settles.
public struct WebLoadingVeil: View {
    public init() {}

    public var body: some View {
        ZStack {
            #if os(macOS)
            Color(nsColor: .textBackgroundColor)
            #else
            Color(uiColor: .systemBackground)
            #endif
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("Loading")
    }
}
