import LChatCore
import SwiftUI
import WebKit

// 🤖 The command engine + panel surface for a NATIVE chat thread. The Mac feed
// renders chat natively, so it has no JS to run mini-app slash commands — this
// per-thread webview is that engine: the same embed page AppThreadWebView uses,
// seeded with mode:"command" (shell.js installCommandHost), which collapses the
// page to just a command's PANEL. The shell keeps it hidden, forwards a typed
// command to window.lchatNative.runCommand, and reveals the webview above the
// composer only while a panel is showing — the webview IS the panel. Posts back
// on the "lchat" handler: {commandHostReady}, {panel: {title, height} | null},
// {panelHeight}, {composerInsert} (a panel inserting into the native composer),
// and {notice} (a command's private "only visible to you" reply).

// What the command-host page tells the shell.
enum CommandHostEvent {
    case panel(title: String, height: CGFloat) // reveal (or retitle) the panel
    case panelClosed                           // collapse it (✕, Escape, app close)
    case panelHeight(CGFloat)                  // late layout settled — resize
    case composerInsert(String)                // insert into the native composer
    case notice(from: String, text: String)    // a private reply — render inline
}

// One thread's command host: the webview, its readiness, and the queue of
// commands typed before the page finished booting. Owned by CommandHostCache
// (which outlives any one SwiftUI view); the feed view on screen points `sink`
// at itself, exactly like the model-cache re-point pattern.
@MainActor
final class CommandHost: NSObject, WKScriptMessageHandler {
    let web: WKWebView
    var sink: ((CommandHostEvent) -> Void)?
    private var ready = false
    private var queued: [String] = []

    init(instance: SavedInstance, thread: ChatThread, myUserId: String, instanceKeyB64: String?) {
        var seed: [String: Any] = [
            "token": instance.deviceToken,
            "name": instance.screenName,
            "myUserId": myUserId,
            "threadId": thread.id,
            "threadKey": thread.threadKeyB64,
            "mode": "command",
        ]
        if let ik = instanceKeyB64 { seed["instanceKey"] = ik }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        if let data = try? JSONSerialization.data(withJSONObject: seed),
           let json = String(data: data, encoding: .utf8) {
            cfg.userContentController.addUserScript(
                WKUserScript(source: "window.__lchatEmbed = \(json);",
                             injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        web = WKWebView(frame: .zero, configuration: cfg)
        super.init()
        // A weak proxy breaks the controller→handler→self→web retain cycle, so
        // an evicted host actually deallocates (teardown also unregisters).
        cfg.userContentController.add(WeakMessageHandler(self), name: "lchat")
        web.setValue(false, forKey: "drawsBackground") // blend with the composer chrome
        if let url = instance.baseURL { web.load(URLRequest(url: url)) }
    }

    // Run a slash command through the page's engine. Booting queues the text —
    // the page flushes on {commandHostReady} — so the first command typed in a
    // thread never races the load.
    func run(_ text: String) {
        guard ready else {
            queued.append(text)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arg = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.runCommand ? window.lchatNative.runCommand(\(arg)[0]) : false",
            completionHandler: nil)
    }

    // Ask the page to dismiss its panel (Escape in the native composer). The
    // actual collapse follows on the {panel: null} post, so the page's onClose
    // hook always runs — never hide the frame directly.
    func dismissPanel() {
        web.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.dismissPanel && window.lchatNative.dismissPanel()",
            completionHandler: nil)
    }

    func teardown() {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "lchat")
        web.stopLoading()
        sink = nil
    }

    // MARK: WKScriptMessageHandler
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        if dict["commandHostReady"] as? Bool == true {
            ready = true
            let pending = queued
            queued = []
            for text in pending { run(text) }
            return
        }
        if dict.keys.contains("panel") {
            if let p = dict["panel"] as? [String: Any] {
                let h = (p["height"] as? NSNumber).map { CGFloat(truncating: $0) } ?? 240
                sink?(.panel(title: p["title"] as? String ?? "", height: h))
            } else {
                sink?(.panelClosed)
            }
            return
        }
        if let h = dict["panelHeight"] as? NSNumber {
            sink?(.panelHeight(CGFloat(truncating: h)))
            return
        }
        if let t = dict["composerInsert"] as? String {
            sink?(.composerInsert(t))
            return
        }
        if let n = dict["notice"] as? [String: Any] {
            sink?(.notice(from: n["from"] as? String ?? "", text: n["text"] as? String ?? ""))
        }
    }
}

// WKUserContentController retains its handlers strongly; this proxy keeps the
// host owning the controller without a cycle (the standard WKWebView pattern).
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

// Keeps each thread's command host alive across thread switches, so a second
// slash command in a revisited chat is instant. Same LRU shape as
// AppWebViewCache; hosts are cheap to rebuild, so the cap stays small.
@MainActor
final class CommandHostCache {
    static let shared = CommandHostCache()

    private struct Entry {
        let host: CommandHost
        let seedKey: String
        var lastUsed = Date()
    }

    private var entries: [String: Entry] = [:] // "instanceID|threadID"
    private let maxEntries = 4

    func host(for instance: SavedInstance, thread: ChatThread,
              myUserId: String, instanceKeyB64: String?) -> CommandHost {
        let key = instance.id + "|" + thread.id
        if var e = entries[key], e.seedKey == thread.threadKeyB64 {
            e.lastUsed = Date()
            entries[key] = e
            return e.host
        }
        entries.removeValue(forKey: key)?.host.teardown()
        let host = CommandHost(instance: instance, thread: thread,
                               myUserId: myUserId, instanceKeyB64: instanceKeyB64)
        entries[key] = Entry(host: host, seedKey: thread.threadKeyB64)
        while entries.count > maxEntries,
              let oldest = entries.filter({ $0.value.host.web.superview == nil })
                  .min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.host.teardown()
        }
        return host
    }
}

// The visible panel: just the host's webview, framed by the composer stack.
struct CommandPanelWebView: NSViewRepresentable {
    let host: CommandHost
    func makeNSView(context: Context) -> WKWebView { host.web }
    func updateNSView(_ web: WKWebView, context: Context) {}
}
