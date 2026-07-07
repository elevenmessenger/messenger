import LChatCore
import SwiftUI
import WebKit

// A mini-app thread's surface inside the native takeover: the app's own web
// interface, embedded per-thread — "Apps stay WKWebView" honored at thread
// granularity instead of flipping the whole app to the web client. Seeded the
// same way iOS's FeedWebCache seeds its per-thread pages: window.__lchatEmbed
// carries the device token + THIS thread's unwrapped key (never the user's
// private key), so the page can render exactly one thread and nothing else.
struct AppThreadWebView: NSViewRepresentable {
    let instance: SavedInstance
    let thread: ChatThread
    let myUserId: String
    let instanceKeyB64: String?

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        if let script = Self.bootScript(instance: instance, thread: thread,
                                        myUserId: myUserId, instanceKeyB64: instanceKeyB64) {
            cfg.userContentController.addUserScript(script)
        }
        let web = WKWebView(frame: .zero, configuration: cfg)
        if let url = instance.baseURL { web.load(URLRequest(url: url)) }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {}

    // Mirrors FeedWebCache.bootScript (iOS): one global that both flags embed
    // mode and carries the seed.
    private static func bootScript(instance: SavedInstance, thread: ChatThread,
                                   myUserId: String, instanceKeyB64: String?) -> WKUserScript? {
        var seed: [String: Any] = [
            "token": instance.deviceToken,
            "name": instance.screenName,
            "myUserId": myUserId,
            "threadId": thread.id,
            "threadKey": thread.threadKeyB64,
        ]
        if let ik = instanceKeyB64 { seed["instanceKey"] = ik }
        guard let data = try? JSONSerialization.data(withJSONObject: seed),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return WKUserScript(source: "window.__lchatEmbed = \(json);",
                            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
