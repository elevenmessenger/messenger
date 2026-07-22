import LChatCore
import WebKit
import UIKit

// Keeps each thread's feed webview (plus its WebBridge) alive after you leave the
// chat, and pre-warms the top chats after a thread-list load — so tapping into a
// chat attaches an already-rendered feed instead of booting the page from scratch
// behind its loading spinner. The native mirror of chat.js's per-thread feed cache
// + prebuild on web/desktop.
//
// The E2E posture is unchanged: every webview is still seeded with exactly ONE
// thread's unwrapped key (never the user private key), so a page can't reach
// another thread's content — we just keep more of those single-thread pages
// around. Parked pages keep their WebSocket, and chat.js reconnects + catches up
// on its own after a drop, so a re-attached feed is already current.
@MainActor
final class FeedWebCache {
    static let shared = FeedWebCache()

    // How many of the newest chats to warm after a thread-list load. Webviews are
    // heavier than the web's cached DOM fragments (a content process + an open
    // socket each), so this and the cap sit well under chat.js's PREBUILD_MAX.
    static let prewarmCount = 5
    private let maxEntries = 8

    private final class Entry {
        let web: WKWebView
        let bridge: WebBridge
        let seedKey: String // the thread key the page was seeded with
        var lastUsed: Date
        init(web: WKWebView, bridge: WebBridge, seedKey: String) {
            self.web = web
            self.bridge = bridge
            self.seedKey = seedKey
            self.lastUsed = Date()
        }
    }

    private var entries: [String: Entry] = [:] // "instanceID|threadID" -> entry

    private init() {
        // Parked feeds are pure cache — shed them under memory pressure.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in FeedWebCache.shared.dropParked() }
        }
        // The boot seed's names map is baked once at webview creation, but
        // parked webviews outlive renames (and a pre-first-refresh open bakes
        // an empty map) — push every fresh fold's names into the live pages.
        NativeFeedModelCache.shared.onNamesUpdate = { [weak self] instanceID, names in
            self?.pushNames(instanceID: instanceID, names: names)
        }
    }

    // Hand a fresh resolved uid → name map to every cached webview of an
    // instance (shell.js __lchatSetNames). Names only — never key material.
    private func pushNames(instanceID: String, names: [String: String]) {
        guard !names.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: names),
              let json = String(data: data, encoding: .utf8) else { return }
        for (key, entry) in entries where key.hasPrefix(instanceID + "|") {
            entry.web.evaluateJavaScript(
                "window.__lchatSetNames && window.__lchatSetNames(\(json)); undefined;",
                completionHandler: nil)
        }
    }

    // The live webview for this thread — reused if we have it, created (and left
    // loading) if not. Marks the entry most-recently-used so eviction spares it.
    // `app` names one of a GROUP's added apps: that pane renders the app's
    // interface instead of the chat feed, and caches separately from the feed
    // (same thread, different surface).
    func webView(for instance: SavedInstance, thread: ChatThread, myUserId: String,
                 instanceKeyB64: String?, app: String? = nil,
                 space: Bool = false) -> WKWebView {
        let e = entry(for: instance, thread: thread, myUserId: myUserId,
                      instanceKeyB64: instanceKeyB64, app: app, space: space)
        e.lastUsed = Date()
        return e.web
    }

    // The bridge that owns this thread's webview. ChatView observes this instead of
    // creating its own, so composer state (staged reply/photo) survives with the page.
    func bridge(for instance: SavedInstance, thread: ChatThread, myUserId: String,
                instanceKeyB64: String?, app: String? = nil,
                defaultView: String = "chat") -> WebBridge {
        entry(for: instance, thread: thread, myUserId: myUserId,
              instanceKeyB64: instanceKeyB64, app: app, defaultView: defaultView).bridge
    }

    // Pre-warm feeds for the given threads (the top of the sidebar): create their
    // webviews off-screen and start the page load, so the first tap attaches a
    // feed that's already rendered. Existing entries are left as they are.
    func warm(instance: SavedInstance, threads: [ChatThread], myUserId: String, instanceKeyB64: String?) {
        for t in threads where !t.threadKeyB64.isEmpty {
            _ = entry(for: instance, thread: t, myUserId: myUserId, instanceKeyB64: instanceKeyB64)
        }
    }

    private func entry(for instance: SavedInstance, thread: ChatThread, myUserId: String,
                       instanceKeyB64: String?, app: String? = nil,
                       defaultView: String = "chat", space: Bool = false) -> Entry {
        // One shared pane per group for ALL its apps (switching apps is a JS
        // call into the same page — WebBridge.setGroupApp — not a reload), so
        // the key marks the surface, not the app — EXCEPT space surfaces:
        // a space app is fixed at page boot (openSpaceApp), so each keeps
        // its own page.
        let key = instance.id + "|" + thread.id
            + (space ? "|space:" + (app ?? "") : (app != nil ? "|groupapps" : ""))
        // Reuse only if the page was seeded with the same thread key — a re-invite /
        // key change makes the parked page stale, so rebuild it.
        if let e = entries[key], e.seedKey == thread.threadKeyB64 { return e }
        if let e = entries.removeValue(forKey: key) { release(e) }
        let e = makeEntry(instance: instance, thread: thread, myUserId: myUserId,
                          instanceKeyB64: instanceKeyB64, app: app, defaultView: defaultView,
                          space: space)
        entries[key] = e
        evictIfNeeded()
        return e
    }

    // The webview construction that used to live in ChatFeedWebView.makeUIView.
    private func makeEntry(instance: SavedInstance, thread: ChatThread, myUserId: String,
                           instanceKeyB64: String?, app: String? = nil,
                           defaultView: String = "chat", space: Bool = false) -> Entry {
        let bridge = WebBridge()
        bridge.origin = instance.origin // the app-catalogue pull's registry key
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        if let script = Self.bootScript(instance: instance, thread: thread, myUserId: myUserId,
                                        instanceKeyB64: instanceKeyB64, app: app,
                                        defaultView: defaultView, space: space) {
            cfg.userContentController.addUserScript(script)
        }
        cfg.userContentController.add(bridge, name: "lchat")
        let web = WKWebView(frame: .zero, configuration: cfg)
        bridge.webView = web
        web.navigationDelegate = bridge
        web.uiDelegate = bridge // opens target="_blank" message links in the system browser
        // The shell owns the insets (they ride in as CSS vars) — don't let WebKit
        // add its own on top when the webview runs full-bleed.
        web.scrollView.contentInsetAdjustmentBehavior = .never
        // A downward drag that meets the keyboard should carry it away with the
        // finger (the Messages feel). The feed scrolls in a nested WebKit overflow
        // scroll view — the page body is pinned at 100% so this outer scrollView
        // never scrolls — so the bridge re-applies .interactive to that inner
        // scroller on load / attach / keyboard-show (see WebBridge below).
        web.scrollView.keyboardDismissMode = .interactive
        bridge.enableInteractiveKeyboardDismiss()
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) { web.isInspectable = true }
        #endif
        if let url = instance.baseURL { web.load(URLRequest(url: url)) }
        return Entry(web: web, bridge: bridge, seedKey: thread.threadKeyB64)
    }

    // Runs before any page script: hand chat.js the embed seed for this thread. Only
    // the thread key crosses over — never the user private key.
    // (AppViewMemory lives below so the seed and ChatView's toggle share one truth.)
    private static func bootScript(instance: SavedInstance, thread: ChatThread, myUserId: String,
                                   instanceKeyB64: String?, app: String? = nil,
                                   defaultView: String = "chat", space: Bool = false) -> WKUserScript? {
        var seed: [String: Any] = [
            "token": instance.deviceToken,
            "name": instance.screenName,
            "myUserId": myUserId,
            "threadId": thread.id,
            "threadKey": thread.threadKeyB64,
            // App-threads open on the remembered view, falling back to the
            // app's own default (registry presentation — a takeover app is
            // its interface). The native header's toggle (ChatView) drives
            // any switch and shares this memory, so the button state and the
            // page always start in agreement, parked OR freshly booted.
            "view": AppViewMemory.views[thread.id] ?? defaultView,
        ]
        if let app {
            // A group's shared app pane: this page is purely that app's
            // interface — the native screen renders the chat itself.
            seed["app"] = app
            seed["view"] = "interface"
        }
        // A SPACE app's surface (docs/native-apps.md phase 4): the seed's
        // thread IS the space thread — bootEmbed folds its installs and opens
        // the app via the web's own openSpaceApp path (never a chat).
        if space { seed["space"] = true }
        if let ik = instanceKeyB64 { seed["instanceKey"] = ik }
        // Per-viewer names (#577): the resolved uid → name map, so the page
        // shows my names for people. Names only — never key material (the
        // embed can't open the nicknames blob, by design).
        let names = NativeFeedModelCache.shared.names(instance: instance.id)
        if !names.isEmpty { seed["names"] = names }
        guard let data = try? JSONSerialization.data(withJSONObject: seed),
              let json = String(data: data, encoding: .utf8) else { return nil }
        // json is a JSON object literal (valid JS). Assigning it as the flag means
        // chat.js both detects embed mode and reads the seed from one global.
        let js = "window.__lchatEmbed = \(json);"
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    // Trim least-recently-opened parked feeds past the cap. A webview that's on
    // screen (in a window) is never evicted, whatever its age.
    private func evictIfNeeded() {
        while entries.count > maxEntries {
            let parked = entries.filter { $0.value.web.window == nil }
            guard let oldest = parked.min(by: { $0.value.lastUsed < $1.value.lastUsed }) else { return }
            if let e = entries.removeValue(forKey: oldest.key) { release(e) }
        }
    }

    private func dropParked() {
        for (key, e) in entries where e.web.window == nil {
            entries.removeValue(forKey: key)
            release(e)
        }
    }

    private func release(_ e: Entry) {
        e.web.stopLoading()
        // The controller retains the bridge; break that so the whole page tears down.
        e.web.configuration.userContentController.removeScriptMessageHandler(forName: "lchat")
    }
}

// The per-thread companion-app view choice ("chat" | "interface") for this
// session — ONE truth shared by the boot seed above (a fresh page opens on it)
// and ChatView's header toggle (its button state + live switches). Session
// memory only, like the web's appThreadView; deliberately not persisted.
enum AppViewMemory {
    static var views: [String: String] = [:]
}

// A GROUP chat's chosen view for this session: nil/absent = the conversation,
// an app id = that added app's interface. The native mirror of the web's
// groupAppView; session memory only, like AppViewMemory.
enum GroupAppMemory {
    static var selection: [String: String] = [:] // thread id -> app id
}
