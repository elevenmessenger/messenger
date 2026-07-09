import LChatCore
import SwiftUI
import WebKit
import os

// Diagnostics for the whole command→panel chain (page load, readiness, every
// post, run/dismiss evals). Watch with:
//   log stream --predicate 'subsystem == "com.elevenmessenger.mac" && category == "commands"'
let cmdLog = Logger(subsystem: "com.elevenmessenger.mac", category: "commands")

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
    case panel(title: String, height: CGFloat, animate: Bool) // reveal (or retitle) the panel
    case panelClosed                           // collapse it (✕, Escape, app close)
    case panelHeight(CGFloat)                  // late layout settled — resize
    case composerInsert(String)                // insert into the native composer
    case notice(from: String, text: String)    // a private reply — render inline
    case commands([WebCommand])                // the engine's catalog — typeahead + forwarding
}

// One entry of the engine's command catalog ({commands} post): everything the
// web CLIENT answers for this thread — built-ins, custom apps, and member
// apps alike — so the native composer forwards and lists them without a
// hardcoded mirror. WebPanelCommands remains only the pre-boot fallback.
struct WebCommand: Equatable {
    let name: String
    let desc: String
    let args: String
}

// A self-thread key handed into the command host's seed, so a command that
// routes to the member's own app-thread (/mood, /todo) emits into the REAL
// thread instead of minting a duplicate. Same trust domain as the seeded
// thread key: the member's own keys, in our own page.
struct SelfThreadKey: Hashable {
    let id: String
    let key: String
    let app: String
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
    private var queued: [(String, ((Bool) -> Void)?)] = []

    // The engine's reported catalog (empty until {commands} arrives).
    private(set) var catalog: [WebCommand] = []

    /// Whether the reported catalog owns this draft's command (first token,
    /// case-insensitive — the same match SlashCommand.parse uses).
    func owns(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.first == "/" else { return false }
        let name = (t.split(separator: " ", maxSplits: 1).first.map(String.init) ?? t).lowercased()
        return catalog.contains { $0.name == name }
    }

    init(instance: SavedInstance, thread: ChatThread, myUserId: String, instanceKeyB64: String?,
         selfKeys: [SelfThreadKey] = []) {
        var seed: [String: Any] = [
            "token": instance.deviceToken,
            "name": instance.screenName,
            "myUserId": myUserId,
            "threadId": thread.id,
            "threadKey": thread.threadKeyB64,
            "mode": "command",
        ]
        if let ik = instanceKeyB64 { seed["instanceKey"] = ik }
        if !selfKeys.isEmpty {
            seed["selfKeys"] = selfKeys.map { ["id": $0.id, "key": $0.key, "app": $0.app] }
        }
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
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground") // blend with the composer chrome
        if let url = instance.baseURL {
            cmdLog.notice("command host loading \(url.absoluteString, privacy: .public) for thread \(thread.id, privacy: .public)")
            web.load(URLRequest(url: url))
        } else {
            cmdLog.error("command host has no base URL (origin \(instance.origin, privacy: .public))")
        }
    }

    // Run a slash command through the page's engine. Booting queues the text —
    // the page flushes on {commandHostReady} — so the first command typed in a
    // thread never races the load.
    // completion(handled): false means the engine declined it (a bot command,
    // or an unknown verb the engine didn't consume) — the caller decides what
    // a declined draft becomes (the composer sends it as a message).
    func run(_ text: String, completion: ((Bool) -> Void)? = nil) {
        guard ready else {
            cmdLog.notice("command queued until the page is ready: \(text, privacy: .public)")
            queued.append((text, completion))
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arg = String(data: data, encoding: .utf8) else {
            completion?(false)
            return
        }
        web.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.runCommand ? window.lchatNative.runCommand(\(arg)[0]) : false"
        ) { result, error in
            let handled = (result as? Bool) ?? ((result as? NSNumber)?.boolValue ?? false)
            if let error {
                cmdLog.error("runCommand eval failed: \(error.localizedDescription, privacy: .public)")
            } else {
                cmdLog.notice("runCommand handled=\(handled) for \(text, privacy: .public)")
            }
            completion?(error == nil && handled)
        }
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
            cmdLog.notice("command host ready (\(self.queued.count) queued)")
            ready = true
            let pending = queued
            queued = []
            for (text, completion) in pending { run(text, completion: completion) }
            return
        }
        if let list = dict["commands"] as? [[String: Any]] {
            catalog = list.compactMap { c in
                guard let name = c["name"] as? String, name.hasPrefix("/") else { return nil }
                return WebCommand(name: name.lowercased(),
                                  desc: (c["desc"] as? String) ?? "",
                                  args: (c["args"] as? String) ?? "")
            }
            cmdLog.notice("command catalog: \(self.catalog.count) commands")
            sink?(.commands(catalog))
            return
        }
        if dict.keys.contains("panel") {
            if let p = dict["panel"] as? [String: Any] {
                let h = (p["height"] as? NSNumber).map { CGFloat(truncating: $0) } ?? 240
                cmdLog.notice("panel open: \(p["title"] as? String ?? "", privacy: .public) height \(h)")
                sink?(.panel(title: p["title"] as? String ?? "", height: h,
                             animate: (p["animate"] as? Bool) ?? true))
            } else {
                cmdLog.notice("panel closed")
                sink?(.panelClosed)
            }
            return
        }
        if let h = dict["panelHeight"] as? NSNumber {
            sink?(.panelHeight(CGFloat(truncating: h)))
            return
        }
        if let t = dict["composerInsert"] as? String {
            cmdLog.notice("composerInsert (\(t.count) chars)")
            sink?(.composerInsert(t))
            return
        }
        if let n = dict["notice"] as? [String: Any] {
            cmdLog.notice("notice from \(n["from"] as? String ?? "", privacy: .public)")
            sink?(.notice(from: n["from"] as? String ?? "", text: n["text"] as? String ?? ""))
            return
        }
        // The page reporting a boot problem ({error} — bootEmbed's catch).
        if let e = dict["error"] as? String {
            cmdLog.error("command host page error: \(e, privacy: .public)")
        }
    }
}

// Load diagnostics: a page that never reaches didFinish explains a silent
// panel better than anything else can.
extension CommandHost: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        cmdLog.notice("command host page loaded")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        cmdLog.error("command host page failed: \(error.localizedDescription, privacy: .public)")
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        cmdLog.error("command host page failed to start: \(error.localizedDescription, privacy: .public)")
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
              myUserId: String, instanceKeyB64: String?,
              selfKeys: [SelfThreadKey] = []) -> CommandHost {
        let key = instance.id + "|" + thread.id
        // The seed key covers the self-thread keys too: a NEW app-thread not in
        // a cached host's seed would make that host mint a duplicate — a fresh
        // host with the full key set replaces it.
        let seedKey = thread.threadKeyB64 + "|" + selfKeys.sorted { $0.id < $1.id }
            .map { $0.id + $0.app }.joined(separator: ",")
        if var e = entries[key], e.seedKey == seedKey {
            e.lastUsed = Date()
            entries[key] = e
            return e.host
        }
        entries.removeValue(forKey: key)?.host.teardown()
        let host = CommandHost(instance: instance, thread: thread,
                               myUserId: myUserId, instanceKeyB64: instanceKeyB64,
                               selfKeys: selfKeys)
        entries[key] = Entry(host: host, seedKey: seedKey)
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
