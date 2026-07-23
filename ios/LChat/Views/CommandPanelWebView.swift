import LChatCore
import SwiftUI
import WebKit

// 🤖 The iOS face of the platform-shared command host (LChatCore
// CommandHost — the generalized command engine, docs/native-apps.md Layer 2):
// just the UIViewRepresentable that frames the host's webview in the composer
// stack. The host itself (page seeding, runCommand forwarding, panel/notice
// posts, command rows, needKey/needAppThread answers) lives in LChatCore,
// shared with the Mac.
struct CommandPanelWebView: UIViewRepresentable {
    let host: CommandHost
    func makeUIView(context: Context) -> WKWebView { host.web }
    func updateUIView(_ web: WKWebView, context: Context) {}
}
