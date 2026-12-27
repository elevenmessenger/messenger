import WebKit
import os

// 🤖 The generalized command host (docs/native-apps.md Layer 2), platform-
// shared: the one component that can EXECUTE app JS is the web framework, so
// native runs the embed page headless (mode:"command" — shell.js
// installCommandHost collapses it to just a command's panel) and talks to it
// over the app-host protocol. Typed slash commands forward to
// window.lchatNative.runCommand; replies ({notice}), panels ({panel}), the
// per-thread command rows (commandItems()), and cross-thread key requests
// ({needKey}/{needAppThread}) ride the "lchat" post handler. Grown from the
// Mac's /emoji//gif panel host — now first-class on both platforms.

public let cmdLog = Logger(subsystem: "com.elevenmessenger.messenger", category: "commands")

/// What the command-host page tells the shell.
public enum CommandHostEvent {
    case panel(title: String, height: CGFloat, animate: Bool) // reveal (or retitle) the panel
    case panelClosed                           // collapse it (✕, Escape, app close)
    case panelHeight(CGFloat)                  // late layout settled — resize
    case composerInsert(String)                // insert into the native composer
    case notice(from: String, text: String)    // a private reply — render inline
    case commands([CommandRow])                // this thread's commandItems() rows landed
}

/// One row of commandCatalog(threadId) (apps.js) — the same rows that feed
/// the web's "/" typeahead and /help, place-stamped. Decoded tolerantly: the
/// web side owns the shape and may grow it.
public struct CommandRow: Codable, Equatable, Sendable {
    public let name: String
    public var desc: String?
    public var args: String?
    /// Answered by a bot in the conversation (send as a message), vs run by
    /// the app framework (forward to the host).
    public var bot: Bool?
    /// Where the data lands: "chat" | "space" | "you" | "" — display hint.
    public var place: String?
    /// An @here/@everyone/@me alternate of a default row.
    public var alt: Bool?

    public init(name: String, desc: String? = nil, args: String? = nil,
                bot: Bool? = nil, place: String? = nil, alt: Bool? = nil) {
        self.name = name
        self.desc = desc
        self.args = args
        self.bot = bot
        self.place = place
        self.alt = alt
    }
}

// One thread's command host: the webview, its readiness, and the queue of
// commands typed before the page finished booting. Owned by CommandHostCache
// (which outlives any one SwiftUI view); the feed view on screen points `sink`
// at itself, exactly like the model-cache re-point pattern.
@MainActor
public final class CommandHost: NSObject, WKScriptMessageHandler {
    public let web: WKWebView
    public var sink: ((CommandHostEvent) -> Void)?
    /// This thread's commandItems() rows, once the page reported them —
    /// feeds the composer typeahead and the bot-or-host forwarding decision.
    public private(set) var commandRows: [CommandRow] = []
    /// Answers {needKey: threadId}: the thread's key (base64url) if THIS
    /// member holds it — set by the platform view alongside `sink`. Only keys
    /// native itself can unwrap, never the private key (the app-host trust
    /// posture, docs/native-apps.md).
    public var keyProvider: ((String) -> String?)?
    /// Answers {needAppThread: {app, title}}: open-or-create the app's
    /// personal thread and return (threadId, threadKeyB64) — the embed can't
    /// resolve app→thread itself (other threads' name_blobs don't decrypt
    /// there), and letting it create would mint duplicates.
    public var appThreadProvider: ((String, String) async -> (id: String, keyB64: String)?)?
    private var ready = false
    private var queued: [String] = []
    private let origin: String // the app-catalogue pull's registry key

    public init(instance: SavedInstance, thread: ChatThread, myUserId: String, instanceKeyB64: String?) {
        origin = instance.origin
        var seed: [String: Any] = [
            "token": instance.deviceToken,
            "name": instance.screenName,
            "myUserId": myUserId,
            "threadId": thread.id,
            "threadKey": thread.threadKeyB64,
            "mode": "command",
        ]
        if let ik = instanceKeyB64 { seed["instanceKey"] = ik }
        // Per-viewer names (#577): names only — never key material.
        let names = NativeFeedModelCache.shared.names(instance: instance.id)
        if !names.isEmpty { seed["names"] = names }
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
        #if os(macOS)
        web.setValue(false, forKey: "drawsBackground") // blend with the composer chrome
        #else
        web.isOpaque = false
        web.backgroundColor = .clear
        #endif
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
    public func run(_ text: String) {
        guard ready else {
            cmdLog.notice("command queued until the page is ready: \(text, privacy: .public)")
            queued.append(text)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arg = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.runCommand ? window.lchatNative.runCommand(\(arg)[0]) : false"
        ) { result, error in
            if let error {
                cmdLog.error("runCommand failed: \(error.localizedDescription, privacy: .public)")
            } else if (result as? Bool) == false {
                cmdLog.notice("command host page has no runCommand bridge (old server?)")
            }
        }
    }

    /// Project one decrypted app event into its chat line (docs/native-apps.md
    /// phase 5) — window.lchatNative.projectEvent, the web's chatMessage /
    /// groupFeedMessage answered by the engine that owns them. The event JSON
    /// is plaintext native already holds; no key material rides the query.
    /// Waits briefly for a booting page; nil = silent (or an older server
    /// without the bridge).
    public func projectEvent(_ eventJSON: String, group: Bool) async -> AppChatProjection.ProjectedLine? {
        for _ in 0..<20 where !ready {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard ready,
              let data = try? JSONSerialization.data(withJSONObject: [eventJSON]),
              let arg = String(data: data, encoding: .utf8) else { return nil }
        let js = """
        (function(a){ var n = window.lchatNative;
          if (!n || !n.projectEvent) return null;
          try { var r = n.projectEvent(JSON.parse(a[0]), \(group ? "true" : "false"));
                return r ? JSON.stringify(r) : null; }
          catch (e) { return null; } })(\(arg))
        """
        return await withCheckedContinuation { cont in
            web.evaluateJavaScript(js) { result, _ in
                guard let s = result as? String,
                      let obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
                      let text = obj["text"] as? String, !text.isEmpty else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: AppChatProjection.ProjectedLine(
                    text: text,
                    action: obj["action"] as? Bool ?? false,
                    title: obj["title"] as? String ?? ""))
            }
        }
    }

    /// The sidebar line for one decrypted app event (docs/native-apps.md
    /// voice surfaces) — the app's own preview hook via
    /// window.lchatNative.previewEvent, defaulting in the engine to the
    /// actor-prefixed chat projection. nil = leave the fast-path line.
    public func previewEvent(_ eventJSON: String, you: Bool) async -> String? {
        for _ in 0..<20 where !ready {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard ready,
              let data = try? JSONSerialization.data(withJSONObject: [eventJSON]),
              let arg = String(data: data, encoding: .utf8) else { return nil }
        let js = """
        (function(a){ var n = window.lchatNative;
          if (!n || !n.previewEvent) return null;
          try { var r = n.previewEvent(JSON.parse(a[0]), \(you ? "true" : "false"));
                return r && r.text ? r.text : null; }
          catch (e) { return null; } })(\(arg))
        """
        return await withCheckedContinuation { cont in
            web.evaluateJavaScript(js) { result, _ in
                cont.resume(returning: (result as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    public func dismissPanel() {
        web.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.dismissPanel && window.lchatNative.dismissPanel()",
            completionHandler: nil)
    }

    /// The app set changed (apps_changed): a CUSTOM app is a plaintext ES
    /// module the page imported at boot — no live re-registration can learn
    /// a new or updated one (the web's own answer is its reload banner). So
    /// the catalogue host reloads its page; the fresh boot re-imports all
    /// three tiers and the ready-pull reports the new set.
    public func reloadForCatalog() {
        ready = false
        commandRows = []
        web.reload()
    }

    public func teardown() {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "lchat")
        web.stopLoading()
        sink = nil
        keyProvider = nil
        appThreadProvider = nil
    }

    // This thread's typeahead/forwarding rows — pulled once the page is ready
    // and re-pulled when the app set changes; installs folding in the page
    // change what commandCatalog returns, so callers may also re-pull on
    // demand (refreshCommandRows).
    public func refreshCommandRows() {
        let js = "window.lchatNative && window.lchatNative.commandItems"
            + " ? JSON.stringify(window.lchatNative.commandItems()) : null"
        web.evaluateJavaScript(js) { [weak self] result, _ in
            guard let json = result as? String,
                  let rows = try? JSONDecoder().decode([CommandRow].self, from: Data(json.utf8))
            else { return }
            Task { @MainActor in
                guard let self else { return }
                self.commandRows = rows
                self.sink?(.commands(rows))
            }
        }
    }

    // MARK: WKScriptMessageHandler
    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        if dict["commandHostReady"] as? Bool == true {
            cmdLog.notice("command host ready (\(self.queued.count) queued)")
            ready = true
            let pending = queued
            queued = []
            for text in pending { run(text) }
            // The host page loaded all three app tiers — pull the live
            // catalogue into the registry, FORCED: a fresh boot's report is
            // authoritative. The once-per-launch latch can't gate this — on
            // apps_changed the old page's {catalogChanged} relay force-pulls
            // its STALE set just before the reload, re-setting the latch, and
            // the fresh page's report (the one that knows the new app) was
            // the pull being skipped. Feed webviews stay latch-gated.
            AppCatalogPull.pull(from: web, origin: origin, force: true)
            refreshCommandRows()
            return
        }
        if dict["catalogChanged"] != nil {
            // The space's app set changed (apps_changed) — re-pull both.
            AppCatalogPull.pull(from: web, origin: origin, force: true)
            refreshCommandRows()
            return
        }
        // Cross-thread routing (docs/native-apps.md phase 3): the page asks
        // for one narrow thread key it wasn't seeded with. Always answer —
        // an empty key resolves the page's wait to an honest failure fast
        // instead of a timeout.
        if let tid = dict["needKey"] as? String {
            let key = keyProvider?(tid) ?? ""
            cmdLog.notice("needKey for thread \(tid, privacy: .public): \(key.isEmpty ? "not held" : "provided", privacy: .public)")
            callBack("__lchatProvideKey", [tid, key])
            return
        }
        if let req = dict["needAppThread"] as? [String: Any], let app = req["app"] as? String {
            let title = req["title"] as? String ?? app
            guard let provider = appThreadProvider else {
                callBack("__lchatProvideAppThread", [app, "", ""])
                return
            }
            Task { @MainActor [weak self] in
                let got = await provider(app, title)
                cmdLog.notice("needAppThread \(app, privacy: .public): \(got == nil ? "unresolved" : "provided", privacy: .public)")
                self?.callBack("__lchatProvideAppThread", [app, got?.id ?? "", got?.keyB64 ?? ""])
            }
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

    // Call one of the page's __lchat* answer hooks with string arguments,
    // JSON-encoded so ids/keys can't break out of the call.
    private func callBack(_ fn: String, _ args: [String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let list = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript(
            "window.\(fn) && window.\(fn)(...\(list))", completionHandler: nil)
    }
}

// Load diagnostics: a page that never reaches didFinish explains a silent
// panel better than anything else can.
extension CommandHost: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        cmdLog.notice("command host page loaded")
    }
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        cmdLog.error("command host page failed: \(error.localizedDescription, privacy: .public)")
    }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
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
public final class CommandHostCache {
    public static let shared = CommandHostCache()

    private struct Entry {
        let host: CommandHost
        let seedKey: String
        var lastUsed = Date()
    }

    private var entries: [String: Entry] = [:] // "instanceID|threadID"
    private let maxEntries = 4

    public func host(for instance: SavedInstance, thread: ChatThread,
                     myUserId: String, instanceKeyB64: String?) -> CommandHost {
        let key = instance.id + "|" + thread.id
        if var e = entries[key], e.seedKey == instance.seed(for: thread) {
            e.lastUsed = Date()
            entries[key] = e
            return e.host
        }
        entries.removeValue(forKey: key)?.host.teardown()
        let host = CommandHost(instance: instance, thread: thread,
                               myUserId: myUserId, instanceKeyB64: instanceKeyB64)
        entries[key] = Entry(host: host, seedKey: instance.seed(for: thread))
        while entries.count > maxEntries,
              let oldest = entries.filter({ $0.value.host.web.superview == nil })
                  .min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            entries.removeValue(forKey: oldest.key)?.host.teardown()
        }
        return host
    }
}
