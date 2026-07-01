import SwiftUI
import WebKit
import AppKit

// Hosts one chat instance's web client (chat.js) in a WKWebView — the "feed as a
// webview" half. All rendering, the composer, the WebSocket and (crucially) every
// bit of encryption stay in the web layer, so there is one audited crypto path and
// the server still only ever sees ciphertext.
//
// Loading strategy: we load the *origin* (`/`) first, not the invite link. Once an
// instance has been joined, its session lives in that origin's persistent
// localStorage, so the feed renders directly. Only when there's no session yet do
// we fall back to the one-time join link to claim it — reloading the join link on
// every open is what produced the "this link doesn't work" error (a spent invite
// re-claimed) when switching between servers.
//
// Window dragging: a WKWebView swallows mouse events, so the OS can't drag the
// window from the web header (unlike a native app). Instead we inject a script that
// detects a drag starting on the header — but not on a button/link/input, which the
// page knows — and forwards the movement to `moveWindow`, which repositions the
// NSWindow. That's the WhatsApp-style "grab the header to move" without a native
// header.
struct ChatFeedWebView: NSViewRepresentable {
    let chat: SavedChat

    func makeCoordinator() -> Coordinator { Coordinator(chat: chat) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()   // persist localStorage/session per origin
        cfg.userContentController.add(context.coordinator, name: "lchatDrag")
        cfg.userContentController.addUserScript(
            WKUserScript(source: Self.dragScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let web = WKWebView(frame: .zero, configuration: cfg)
        context.coordinator.webView = web
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        web.setValue(false, forKey: "drawsBackground")   // let the page's own bg show
        #if DEBUG
        if #available(macOS 13.3, *) { web.isInspectable = true }
        #endif
        if let start = chat.origin ?? URL(string: chat.url) {
            web.load(URLRequest(url: start))
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {}

    // Runs on every page load. Starts a window-drag when the user presses in the
    // header (`.thread-head`/`.side-head`) on a non-interactive element, and streams
    // the pointer delta to native until mouse-up.
    private static let dragScript = """
    (function () {
      if (window.__lchatDragInstalled) return;
      window.__lchatDragInstalled = true;
      var INTERACTIVE = 'button, a, input, textarea, select, label, [role="button"], [contenteditable="true"], svg';
      function inHeader(el) { return el && el.closest && el.closest('.thread-head, .side-head'); }
      function interactive(el) { return el && el.closest && el.closest(INTERACTIVE); }
      function post(m) { try { window.webkit.messageHandlers.lchatDrag.postMessage(m); } catch (e) {} }
      document.addEventListener('mousedown', function (e) {
        if (e.button !== 0 || !inHeader(e.target) || interactive(e.target)) return;
        e.preventDefault();
        function move(ev) { post({ dx: ev.movementX, dy: ev.movementY }); }
        function up() {
          document.removeEventListener('mousemove', move, true);
          document.removeEventListener('mouseup', up, true);
        }
        document.addEventListener('mousemove', move, true);
        document.addEventListener('mouseup', up, true);
      }, true);
    })();
    """

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
        private let chat: SavedChat
        private var didAttemptJoin = false
        weak var webView: WKWebView?

        init(chat: SavedChat) { self.chat = chat }

        // Move the window by the pointer delta the injected header-drag reports.
        // Web y grows downward; AppKit's grows upward, so dy is subtracted.
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "lchatDrag",
                  let body = message.body as? [String: Any],
                  let window = webView?.window else { return }
            let dx = (body["dx"] as? Double) ?? 0
            let dy = (body["dy"] as? Double) ?? 0
            guard dx != 0 || dy != 0 else { return }
            var origin = window.frame.origin
            origin.x += dx
            origin.y -= dy
            window.setFrameOrigin(origin)
        }

        // After the origin loads, if this origin has no stored session, claim the
        // invite once via the join link. Guarded so we never loop or re-claim.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !didAttemptJoin, let joinURL = URL(string: chat.url) else { return }
            webView.evaluateJavaScript("localStorage.getItem('lchat_session')") { [weak self] result, _ in
                guard let self, !self.didAttemptJoin else { return }
                let hasSession = (result as? String).map { !$0.isEmpty } ?? false
                if !hasSession {
                    self.didAttemptJoin = true
                    webView.load(URLRequest(url: joinURL))
                }
            }
        }

        // Unlike iOS, macOS WKWebView does NOT present a file picker for
        // <input type="file"> on its own — the app must implement this hook, or the
        // web composer's "+" attach button silently does nothing.
        func webView(_ webView: WKWebView,
                     runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping ([URL]?) -> Void) {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.begin { response in
                completionHandler(response == .OK ? panel.urls : nil)
            }
        }
    }
}
