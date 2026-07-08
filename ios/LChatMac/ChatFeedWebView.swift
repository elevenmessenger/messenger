import SwiftUI
import WebKit
import AppKit
import UniformTypeIdentifiers
import UserNotifications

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
// window from the web header. Instead we inject a script that detects a drag on the
// header (not on a button) and forwards the movement to `moveWindow`.
//
// File drag-and-drop: macOS WKWebView doesn't reliably deliver Finder file-drops to
// the page's DOM, so DropWebView intercepts them natively and feeds the bytes into
// chat.js's own file input (`window.__lchatAddFiles`) — the same path a picked file
// takes, so processing/encryption/upload all stay in the web layer.
struct ChatFeedWebView: NSViewRepresentable {
    let chat: SavedChat
    let app: MacAppState
    let isActive: Bool
    // Re-runs updateNSView when the Text Size pref changes so the live page
    // re-renders at the new size without a reload.
    @AppStorage(ChatTextSize.key) private var chatTextSize = ChatTextSize.defaultSize

    func makeCoordinator() -> Coordinator { Coordinator(chat: chat, app: app) }

    // Drive the web feed's text size from the native pref via the page's
    // --msg-font-size variable (style.css). At the default the override is
    // REMOVED, so the web's own theme-sheet slider (a browser-local pref)
    // still rules until the Mac pref is deliberately moved.
    static func textSizeJS(_ size: Double) -> String {
        let px = Int(ChatTextSize.snap(size))
        return px == Int(ChatTextSize.defaultSize)
            ? "document.documentElement.style.removeProperty('--msg-font-size')"
            : "document.documentElement.style.setProperty('--msg-font-size','\(px)px')"
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()   // persist localStorage/session per origin
        // Advertise the native wrapper in the UA too (a reusable signal), but the
        // load-bearing bit is this: tag <html>.native at document-start on EVERY
        // load/navigation/reload, from the app side. That's what makes the native
        // styling (dropped hand cursors, non-selectable header, …) survive reloads —
        // relying on the server page's own UA detection wasn't reliable.
        cfg.applicationNameForUserAgent = "lchatMac"
        cfg.userContentController.addUserScript(
            WKUserScript(source: "document.documentElement.classList.add('native')",
                         injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        cfg.userContentController.add(context.coordinator, name: "lchatDrag")
        cfg.userContentController.add(context.coordinator, name: "lchatNotify")
        cfg.userContentController.add(context.coordinator, name: "lchatTheme")
        cfg.userContentController.add(context.coordinator, name: "lchatMenu")
        cfg.userContentController.addUserScript(
            WKUserScript(source: Self.injectedScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let web = DropWebView(frame: .zero, configuration: cfg)
        web.registerForDraggedTypes([.fileURL])
        web.onDropFiles = { [weak coordinator = context.coordinator] urls in
            coordinator?.handleDroppedFiles(urls)
        }
        web.onDragActive = { [weak coordinator = context.coordinator] active in
            coordinator?.setDragOverlay(active)
        }
        context.coordinator.webView = web
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = false   // no two-finger swipe nav
        web.setValue(false, forKey: "drawsBackground")   // let the page's own bg show
        #if DEBUG
        if #available(macOS 13.3, *) { web.isInspectable = true }
        #endif
        if let start = chat.origin ?? URL(string: chat.url) {
            // Hard load (like a browser shift-reload): WKWebView's subresource
            // cache can hang on to /static/*.js past the server's no-cache, so a
            // relaunch could keep running week-old app code against a redeployed
            // server. The assets are small; always fetch them fresh at launch.
            web.load(URLRequest(url: start, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData))
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        // Track the selected instance's webview so a dropped (or picked) file is always
        // injected into the feed you're viewing — never a hidden, stacked instance's
        // webview (which is how drops leaked to a different chat). That routing in
        // handleDroppedFiles is the sole guarantee: every webview stays registered for
        // file drags, because WKWebView wipes the view's registered drag types on each
        // navigation. Keeping only the selected one registered left dead states where
        // no view accepted the drop at all — it silently did nothing until the next
        // chat switch re-registered the visible webview.
        if isActive { app.activeWebView = web }
        web.registerForDraggedTypes([.fileURL])
        web.evaluateJavaScript(Self.textSizeJS(chatTextSize), completionHandler: nil)
    }

    // Runs on every page load. (1) Window drag: start a native window-drag when the
    // user presses in the header on a non-interactive element and stream the pointer
    // delta to native. (2) __lchatAddFiles: rebuild dropped files and hand them to
    // chat.js's file input so they go through the normal attachment path.
    private static let injectedScript = """
    (function () {
      if (window.__lchatInstalled) return;
      window.__lchatInstalled = true;

      // Kill the macOS webview rubber-band: a two-finger swipe past the edge would
      // otherwise bounce/scroll the whole viewport (there's no native API for it).
      var _oss = document.createElement('style');
      _oss.textContent = 'html,body{overscroll-behavior:none!important;}';
      (document.head || document.documentElement).appendChild(_oss);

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

      window.__lchatAddFiles = function (items) {
        var input = document.getElementById('file-input');
        if (!input || !items || !items.length) return;
        var dt = new DataTransfer();
        for (var i = 0; i < items.length; i++) {
          var it = items[i], bin = atob(it.b64), bytes = new Uint8Array(bin.length);
          for (var j = 0; j < bin.length; j++) bytes[j] = bin.charCodeAt(j);
          dt.items.add(new File([bytes], it.name, { type: it.type }));
        }
        input.files = dt.files;
        input.dispatchEvent(new Event('change', { bubbles: true }));
      };

      // Report the web feed's appearance CHOICE to native so the app chrome (rail,
      // palette, title bar) matches. chat.js sets color-scheme on <html> to 'light',
      // 'dark', or 'light dark' (follow OS). Crucially we report the mode, never a
      // resolved boolean: inside a WKWebView, prefers-color-scheme reflects
      // NSApp.appearance — so resolving 'system' here reads back whatever native
      // last pinned, and a forced dark could never release to the real OS setting.
      function effectiveMode() {
        var cs = document.documentElement.style.colorScheme || '';
        if (cs.indexOf('dark') !== -1 && cs.indexOf('light') === -1) return 'dark';
        if (cs.indexOf('light') !== -1 && cs.indexOf('dark') === -1) return 'light';
        return 'system';
      }
      function reportTheme() {
        try { window.webkit.messageHandlers.lchatTheme.postMessage({ mode: effectiveMode() }); } catch (e) {}
      }
      new MutationObserver(reportTheme).observe(document.documentElement, { attributes: true, attributeFilter: ['style', 'data-theme'] });
      reportTheme();
    })();
    """

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler, WKDownloadDelegate {
        private let chat: SavedChat
        private let app: MacAppState
        private var didAttemptJoin = false
        weak var webView: WKWebView?
        // Where each in-flight download is being written, so we can reveal it in
        // Finder on finish (WKDownload doesn't hand the final URL back to didFinish).
        private var downloadDestinations: [WKDownload: URL] = [:]

        init(chat: SavedChat, app: MacAppState) {
            self.chat = chat
            self.app = app
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(appDidBecomeActive),
                name: NSApplication.didBecomeActiveNotification, object: nil)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        // When Eleven regains focus, drop the caret into the selected instance's
        // message box so you can start typing immediately. Only the active instance
        // reacts, and only when a composer is present.
        @objc private func appDidBecomeActive() {
            guard app.selection == chat.id else { return }
            focusComposer()
        }

        // Put the caret in this instance's message box so you can type right away —
        // used on app re-focus and after adding a file. Routes through shell.js's
        // window.lchatFocusComposer, which targets the live (id-less) chat.js
        // composer and no-ops on touch / when another field is focused. No-op when
        // no composer is present.
        func focusComposer() {
            guard let web = app.activeWebView ?? webView else { return }
            DispatchQueue.main.async { [app] in
                // Never steal the keyboard from the ⌘K palette: re-activating the
                // app (or finishing a file pick) while it's open must leave the
                // palette driving — making the webview first responder here is
                // exactly what knocked its field out.
                guard !app.showPalette else { return }
                web.window?.makeFirstResponder(web)
                web.evaluateJavaScript(
                    "window.lchatFocusComposer && window.lchatFocusComposer()",
                    completionHandler: nil)
            }
        }

        // Read dropped files (non-sandboxed, so plain reads work) and hand them to
        // chat.js's file input. Base64 crosses the JS bridge safely. The reads +
        // base64 encodes run off main — a dropped video is tens of MB, and doing
        // both synchronously froze the app for the whole encode.
        func handleDroppedFiles(_ urls: [URL]) {
            // Route to the SELECTED instance's webview: whichever hidden webview's
            // NSView caught the Finder drop, the file must land in the feed you're
            // viewing — not a different chat.
            guard let web = app.activeWebView ?? webView else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var items: [[String: String]] = []
                for url in urls {
                    guard let data = try? Data(contentsOf: url) else { continue }
                    let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    items.append(["b64": data.base64EncodedString(), "name": url.lastPathComponent, "type": type])
                }
                guard !items.isEmpty,
                      let json = try? JSONSerialization.data(withJSONObject: items),
                      let arg = String(data: json, encoding: .utf8) else { return }
                DispatchQueue.main.async {
                    web.evaluateJavaScript("window.__lchatAddFiles && window.__lchatAddFiles(\(arg))", completionHandler: nil)
                    self?.focusComposer() // after a drop, focus the message box so you can add a caption
                }
            }
        }

        // Show/hide the page's .drop-overlay hover state during a Finder drag. The
        // native layer intercepts the drag (a WKWebView won't surface it to the
        // page), so the page's own dragenter/leave never fire — drive it from here.
        // Routed to the selected instance's webview, like handleDroppedFiles, so the
        // hover state shows on the chat you're viewing.
        func setDragOverlay(_ active: Bool) {
            guard let web = app.activeWebView ?? webView else { return }
            web.evaluateJavaScript("window.__lchatDropOverlay && window.__lchatDropOverlay(\(active))", completionHandler: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "lchatDrag": moveWindow(message)
            case "lchatNotify": showNotification(message)
            case "lchatMenu": showNativeMenu(message)
            case "lchatTheme":
                if let body = message.body as? [String: Any], let mode = body["mode"] as? String {
                    app.setAppearance(mode: mode, for: chat.id)
                }
            default: break
            }
        }

        // Move the window by the pointer delta the injected header-drag reports.
        private func moveWindow(_ message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let window = webView?.window else { return }
            let dx = (body["dx"] as? Double) ?? 0
            let dy = (body["dy"] as? Double) ?? 0
            guard dx != 0 || dy != 0 else { return }
            var origin = window.frame.origin
            origin.x += dx
            origin.y -= dy   // web y grows downward; AppKit's grows upward
            window.setFrameOrigin(origin)
        }

        // Post a local (non-APNs) notification for a message chat.js decrypted. The
        // web layer already suppressed your own messages + the chat you're reading;
        // we just display it, tagged with this instance so a tap can jump back.
        private func showNotification(_ message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let content = UNMutableNotificationContent()
            content.title = (body["title"] as? String) ?? "New message"
            content.body = (body["body"] as? String) ?? ""
            content.sound = .default
            content.userInfo = ["instance": chat.id, "thread": (body["thread"] as? String) ?? ""]
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            )
        }

        // Render a web kebab dropdown as a real NSMenu. chat.js posts the visible
        // items (mirroring its own DOM menu) plus the button's rect; we pop up a
        // native menu and, on selection, call back so the web layer clicks the
        // real item — one source of truth for what each option does. A `.danger`
        // item (Leave / Delete) gets a leading separator, the native idiom for a
        // destructive action set off from the rest.
        private func showNativeMenu(_ message: WKScriptMessage) {
            guard let web = message.webView ?? webView,
                  let body = message.body as? [String: Any],
                  let token = body["token"] as? Int,
                  let rawItems = body["items"] as? [[String: Any]] else { return }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for raw in rawItems {
                guard let id = raw["id"] as? String, let label = raw["label"] as? String else { continue }
                if (raw["danger"] as? Bool) == true, let last = menu.items.last, !last.isSeparatorItem {
                    menu.addItem(.separator())
                }
                let item = NSMenuItem(title: label, action: #selector(nativeMenuPicked(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ["token": token, "id": id, "web": web]
                menu.addItem(item)
            }
            guard !menu.items.isEmpty else { return }
            // Drop the menu from the button's bottom-left. The web rect is
            // top-left origin / y-down; convert into the webview's coordinate
            // space (which may or may not be flipped).
            let anchor = body["anchor"] as? [String: Any]
            let x = (anchor?["x"] as? Double) ?? 0
            let bottom = ((anchor?["y"] as? Double) ?? 0) + ((anchor?["h"] as? Double) ?? 0)
            let point = NSPoint(x: x, y: web.isFlipped ? bottom : web.bounds.height - bottom)
            // popUp blocks until the menu closes; the item action (if any) has
            // fired by then. The trailing null-pick clears the pending token on
            // dismissal, and is a no-op if an item was already picked.
            menu.popUp(positioning: nil, at: point, in: web)
            web.evaluateJavaScript("window.__lchatMenuPick && window.__lchatMenuPick(\(token), null)", completionHandler: nil)
        }

        @objc private func nativeMenuPicked(_ sender: NSMenuItem) {
            guard let info = sender.representedObject as? [String: Any],
                  let token = info["token"] as? Int,
                  let id = info["id"] as? String,
                  let web = info["web"] as? WKWebView else { return }
            let safeID = id.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            web.evaluateJavaScript("window.__lchatMenuPick && window.__lchatMenuPick(\(token), '\(safeID)')", completionHandler: nil)
        }

        // After the origin loads: a stored session means we're signed in — extract
        // the identity natively (below). No session → claim the invite once via the
        // join link, guarded so we never loop or re-claim.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // WKWebView clobbers the view's registered drag types during navigation,
            // so re-assert file-drop registration after every page load.
            webView.registerForDraggedTypes([.fileURL])
            // A navigation wipes inline styles — re-apply the text-size pref.
            webView.evaluateJavaScript(ChatFeedWebView.textSizeJS(ChatTextSize.current),
                                       completionHandler: nil)
            // Only the instance's OWN origin counts — for the join fallback AND the
            // identity extraction. The page can navigate to another origin (a link,
            // or the passkey-backup flow visiting the home server): "no session" on
            // a foreign origin must NEVER replay the one-time invite (that's what
            // produced a spurious "this invite was just used" after a backup
            // redirect), and a foreign session must never be stored as this chat's.
            if let cur = webView.url, let base = chat.origin,
               !(cur.scheme == base.scheme && cur.host == base.host && cur.port == base.port) {
                return
            }
            webView.evaluateJavaScript("localStorage.getItem('lchat_session')") { [weak self] result, _ in
                guard let self else { return }
                if let raw = result as? String, !raw.isEmpty {
                    // Runs on every own-origin load — noteIdentity ignores an
                    // unchanged session, and a fresh join's session (written just
                    // before join.js navigates home) is picked up right here.
                    self.extractIdentity(raw)
                } else if !self.didAttemptJoin, let joinURL = URL(string: self.chat.url) {
                    self.didAttemptJoin = true
                    webView.load(URLRequest(url: joinURL))
                }
            }
        }

        // The webview's session IS the identity: join.js stores {token, name,
        // userPub, userPriv} — exactly a SavedInstance minus the origin. Park it
        // in the native store (Keychain) so the native layer holds the same keys
        // the page uses; nothing is re-keyed and the key still never leaves the
        // device. This is the whole Mac "migration": every already-joined chat
        // passes through here the first time its feed loads.
        private func extractIdentity(_ sessionJSON: String) {
            struct WebSession: Decodable {
                let token: String
                let name: String
                let userPub: String
                let userPriv: String
            }
            guard let s = try? JSONDecoder().decode(WebSession.self, from: Data(sessionJSON.utf8)),
                  let origin = chat.origin?.absoluteString else { return }
            // evaluateJavaScript completions arrive on the main thread; app state
            // is main-thread-owned, so this is a plain call.
            app.noteIdentity(origin: origin, token: s.token, name: s.name,
                             userPub: s.userPub, userPriv: s.userPriv)
        }

        // macOS WKWebView needs this hook or the composer's "+" file picker does
        // nothing (unlike iOS).
        func webView(_ webView: WKWebView,
                     runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping ([URL]?) -> Void) {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.begin { [weak self] response in
                completionHandler(response == .OK ? panel.urls : nil)
                if response == .OK { self?.focusComposer() }
            }
        }

        // WKUIDelegate shows nothing for window.confirm()/alert() unless we implement
        // these — chat.js's "Cancel invite", "Remove from group", "Leave group", "Sign
        // out", and delete-message confirms all silently no-op without them. Use a
        // sheet, not NSAlert.runModal(): confirm()/alert() block the page's JS thread
        // until completionHandler fires, and a nested runModal loop risks the same
        // webview freeze the notifyError() comment in chat.js warns about.
        func webView(_ webView: WKWebView,
                     runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            let alert = NSAlert()
            alert.messageText = message
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            if let window = webView.window {
                alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
            } else {
                completionHandler(alert.runModal() == .alertFirstButtonReturn)
            }
        }

        // Same gap as runJavaScriptConfirmPanelWithMessage above, for window.alert() —
        // on Mac chat.js's `embed` is always nil, so notifyError() and upload-error
        // messages call plain alert() rather than posting to the native shell.
        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            let alert = NSAlert()
            alert.messageText = message
            alert.addButton(withTitle: "OK")
            if let window = webView.window {
                alert.beginSheetModal(for: window) { _ in completionHandler() }
            } else {
                alert.runModal()
                completionHandler()
            }
        }

        // Message links and link-preview cards render as target="_blank" anchors
        // (chat.js), which WebKit routes here as a new-window request rather than a
        // normal navigation. With no WKUIDelegate handling it, the click did nothing.
        // Hand it to the OS default browser instead of ever creating a child webview.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
            }
            return nil
        }

        // A file chip (chat.js) and the lightbox's "Save Image" both render as
        // download-attributed anchors pointing at an in-page blob: URL. WKWebView
        // routes those here with shouldPerformDownload set; without turning them into
        // a real WKDownload the click silently does nothing (there's no download UI at
        // all on macOS). Everything else — the join redirect, in-app navigation — is a
        // normal load and passes through.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        // Save straight to ~/Downloads (Safari-like), matching what a click does in the
        // web app — no per-file save panel. WebKit fails the download if the URL already
        // exists, so a colliding name gets " 2", " 3", … appended (as Finder would).
        func download(_ download: WKDownload,
                      decideDestinationUsing response: URLResponse,
                      suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dest = Self.uniqueDestination(in: dir, filename: suggestedFilename)
            downloadDestinations[download] = dest
            completionHandler(dest)
        }

        // No download shelf in the app, so reveal the saved file in Finder — otherwise a
        // silent write leaves no sign the download worked.
        func downloadDidFinish(_ download: WKDownload) {
            guard let url = downloadDestinations.removeValue(forKey: download) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            downloadDestinations.removeValue(forKey: download)
            let alert = NSAlert()
            alert.messageText = "Download failed"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            if let window = webView?.window {
                alert.beginSheetModal(for: window, completionHandler: nil)
            } else {
                alert.runModal()
            }
        }

        // A destination that doesn't yet exist (WebKit refuses to overwrite): "name.ext",
        // then "name 2.ext", "name 3.ext", … — the Finder convention.
        private static func uniqueDestination(in dir: URL, filename: String) -> URL {
            let fm = FileManager.default
            let name = filename.isEmpty ? "download" : filename
            var candidate = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: candidate.path) else { return candidate }
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            var n = 2
            repeat {
                let next = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
                candidate = dir.appendingPathComponent(next)
                n += 1
            } while fm.fileExists(atPath: candidate.path)
            return candidate
        }
    }
}

// A WKWebView that accepts Finder file-drops itself (macOS WKWebView otherwise
// won't surface them to the page). Non-file drags aren't registered, so the
// webview's own behaviour is unaffected for those.
final class DropWebView: WKWebView {
    var onDropFiles: (([URL]) -> Void)?
    // Toggled as a file drag enters/leaves so the page can show its .drop-overlay
    // hover state — WebKit swallows the drag natively, so the web dragenter/leave
    // never fire in the app (see chat.js window.__lchatDropOverlay).
    var onDragActive: ((Bool) -> Void)?
    private let fileOpts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = fileDrag(sender)
        if op == .copy { onDragActive?(true) }   // show the drop overlay while a file hovers
        return op
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { fileDrag(sender) }

    // Hide the overlay whenever the drag leaves or ends without a successful drop
    // (dragged back out, or cancelled) — performDragOperation covers the drop case.
    override func draggingExited(_ sender: NSDraggingInfo?) { onDragActive?(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { onDragActive?(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDragActive?(false)   // drop landed — clear the hover overlay
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: fileOpts) as? [URL],
              !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }

    // A chat window, not a browser: drop WebKit's navigation context-menu items
    // (Reload / Back / Forward / Open Frame) so a right-click doesn't offer them.
    // Text/link items (Copy, Look Up, spellcheck) are left intact.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let navItems = ["Reload", "GoBack", "GoForward", "OpenFrameInNewWindow"]
        menu.items.removeAll { item in
            guard let id = item.identifier?.rawValue else { return false }
            return navItems.contains { id.contains($0) }
        }
    }

    private func fileDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: fileOpts) ? .copy : NSDragOperation()
    }
}
