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

    // Hands out the CACHED page — a detached WKWebView keeps its page, so
    // toggling Chat | Both | View reattaches the same live app instead of
    // reloading it on every click.
    func makeNSView(context: Context) -> WKWebView {
        AppWebViewCache.shared.webView(for: instance, thread: thread,
                                       myUserId: myUserId, instanceKeyB64: instanceKeyB64)
    }

    func updateNSView(_ web: WKWebView, context: Context) {}

    // Mirrors FeedWebCache.bootScript (iOS): one global that both flags embed
    // mode and carries the seed.
    fileprivate static func bootScript(instance: SavedInstance, thread: ChatThread,
                                       myUserId: String, instanceKeyB64: String?) -> WKUserScript? {
        var seed: [String: Any] = [
            "token": instance.deviceToken,
            "name": instance.screenName,
            "myUserId": myUserId,
            "threadId": thread.id,
            "threadKey": thread.threadKeyB64,
        ]
        if let ik = instanceKeyB64 { seed["instanceKey"] = ik }
        // A natively-created space arms its admin setup conversation here
        // (bootEmbed → maybeStartEmbedSetup; chat-only apps keep the chat
        // surface, so the forced interface view below doesn't apply to it).
        if thread.appId == "setup", SetupLanding.isPending(instance) { seed["armSetup"] = true }
        // The native split renders chat itself — this page is purely the
        // app's INTERFACE (app threads otherwise default to their chat view).
        seed["view"] = "interface"
        guard let data = try? JSONSerialization.data(withJSONObject: seed),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return WKUserScript(source: "window.__lchatEmbed = \(json);",
                            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}

// Keeps each app thread's webview alive across Chat | Both | View toggles and
// thread switches — a detached WKWebView keeps its page, so reattaching is
// instant with no reload. Small LRU; the Mac cousin of iOS's FeedWebCache.
@MainActor
final class AppWebViewCache {
    static let shared = AppWebViewCache()

    private struct Entry {
        let web: WKWebView
        let seedKey: String
        var lastUsed = Date()
    }

    private var entries: [String: Entry] = [:] // "instanceID|threadID"
    private let maxEntries = 6

    func webView(for instance: SavedInstance, thread: ChatThread,
                 myUserId: String, instanceKeyB64: String?) -> WKWebView {
        let key = instance.id + "|" + thread.id
        // Reuse only if seeded with the same thread key — a re-wrap = stale page.
        if var e = entries[key], e.seedKey == thread.threadKeyB64 {
            e.lastUsed = Date()
            entries[key] = e
            return e.web
        }
        entries.removeValue(forKey: key)?.web.stopLoading()
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        if let script = AppThreadWebView.bootScript(instance: instance, thread: thread,
                                                    myUserId: myUserId,
                                                    instanceKeyB64: instanceKeyB64) {
            cfg.userContentController.addUserScript(script)
        }
        let web = WKWebView(frame: .zero, configuration: cfg)
        if let url = instance.baseURL { web.load(URLRequest(url: url)) }
        entries[key] = Entry(web: web, seedKey: thread.threadKeyB64)
        while entries.count > maxEntries,
              let oldest = entries.filter({ $0.value.web.superview == nil })
                  .min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.web.stopLoading()
        }
        return web
    }
}
