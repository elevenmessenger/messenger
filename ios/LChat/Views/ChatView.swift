import SwiftUI
import WebKit
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// One thread's feed. Hybrid: the message *feed* is the web client (chat.js) running
// in a WKWebView in embed mode — so rendering, reactions, edits, replies, typing and
// attachments ship for free — while the native shell provides the title and composer.
//
// E2E is preserved and tightened: native unwraps this thread's AES key (Keychain
// private key, never leaves the device) and seeds ONLY that key into the page via
// window.__lchatEmbed. chat.js does all message crypto with it. The webview never
// sees the user private key or any other thread's key, so a single thread's page
// can't reach another thread's content.
//
// The native composer forwards typed text to chat.js's window.lchatNative.sendText;
// the + button stages a photo via window.lchatNative.stageAttachment. Both run the
// one crypto/upload path (the web layer).
struct ChatView: View {
    @StateObject private var bridge = WebBridge()

    @State private var text = ""
    @State private var composerFocused = false
    @State private var showPhotos = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var attachError: String?

    let instance: SavedInstance
    let thread: Thread
    var myUserId: String = ""
    let instanceKeyB64: String?

    private var isMac: Bool { ProcessInfo.processInfo.isMacCatalystApp }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bridge.attachmentStaged
    }

    var body: some View {
        ZStack {
            if let url = instance.baseURL {
                // Full-bleed: the feed scrolls under the (glass) nav bar and the
                // floating composer. The page gets the real insets as CSS vars via
                // the geometry probe below, so messages clear the bars + keyboard.
                ChatFeedWebView(instance: instance, thread: thread, myUserId: myUserId,
                                instanceKeyB64: instanceKeyB64, origin: url, bridge: bridge)
                    .ignoresSafeArea()
                // The probe spans the safe region (between the glass bars, above the
                // keyboard); the bars' heights are the gaps between its global frame
                // and the screen edges. A full-bleed GeometryReader can't do this —
                // once it ignores the safe area, it reports zero insets.
                GeometryReader { geo in
                    let frame = geo.frame(in: .global)
                    Color.clear
                        .onChange(of: frame, initial: true) { _, f in
                            let screenH = UIScreen.main.bounds.height
                            bridge.setInsets(top: max(0, f.minY), bottom: max(0, screenH - f.maxY))
                        }
                }
                .allowsHitTesting(false)
            } else {
                ContentUnavailableView("Can't open this chat", systemImage: "exclamationmark.triangle",
                                       description: Text("This chat's address is invalid."))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if instance.baseURL != nil { composer }
        }
        .background(EdgeOnlyBackGesture())
        .modifier(GlassNavigationBar())
        .navigationTitle(isMac ? "" : thread.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if isMac { composerFocused = true } }
        #if targetEnvironment(macCatalyst)
        .background(MacWindowTitle(title: thread.title))
        #endif
        .alert("Couldn’t attach that",
               isPresented: Binding(get: { attachError != nil }, set: { if !$0 { attachError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachError ?? "")
        }
        .onChange(of: bridge.lastError) { _, msg in
            if let msg { attachError = msg; bridge.lastError = nil }
        }
    }

    // Toggling a picker's isPresented binding directly inside a Menu action races with
    // the menu's own dismissal (the picker can fail to appear on Mac Catalyst). Defer
    // the toggle until after the menu has gone.
    private func presentAfterMenu(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: action)
    }

    // MARK: Composer (native input, web send)

    // Floats over the feed (installed via safeAreaInset): a glass plus-button and
    // input capsule on iOS 26, thin material before that — no opaque bar, the
    // messages show through underneath (the Signal/Messages look).
    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button { presentAfterMenu { showPhotos = true } } label: { Label("Photo Library", systemImage: "photo") }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 36, height: 36)
                    .floatingGlass(in: Circle())
            }
            .buttonStyle(.plain)

            HStack(alignment: .bottom, spacing: 6) {
                ComposerField(
                    text: $text,
                    focused: $composerFocused,
                    placeholder: "Message",
                    sendOnReturn: isMac,
                    onSend: { if canSend { send() } }
                )
                .padding(.leading, 14)
                .padding(.vertical, 8)

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .padding(.trailing, 4)
                .padding(.bottom, 4)
            }
            .floatingGlass(in: RoundedRectangle(cornerRadius: 22))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .photosPicker(isPresented: $showPhotos, selection: $pickerItem, matching: .images)
        .onChange(of: pickerItem) { _, item in stagePhoto(item) }
    }

    // MARK: Actions

    private func send() {
        bridge.sendText(text) { sent in
            // Only clear on success: if the socket wasn't ready, keep the text so
            // nothing is lost and the user can retry.
            if sent { text = "" }
            composerFocused = true
        }
    }

    private func stagePhoto(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            pickerItem = nil
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    attachError = "Couldn’t read that photo."
                    return
                }
                bridge.stageAttachment(data, name: "image.jpg", type: "image/jpeg")
            } catch {
                attachError = "Couldn’t read that photo: \(error.localizedDescription)"
            }
        }
    }
}

// Holds a reference to the live WKWebView so the native composer can drive the web
// client's send() path, and receives staged-attachment state + errors back.
final class WebBridge: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    weak var webView: WKWebView?

    // The native shell's floating bars + keyboard, as CSS pixel insets. The page
    // pads the feed with these (--native-top/bottom-inset in style.css) so
    // messages scroll under the glass but rest clear of it. Kept and re-applied
    // on every page load (the vars live on <html>, which navigation resets).
    private var topInset: CGFloat = 0
    private var bottomInset: CGFloat = 0

    func setInsets(top: CGFloat, bottom: CGFloat) {
        guard top != topInset || bottom != bottomInset else { return }
        topInset = top
        bottomInset = bottom
        applyInsets()
    }

    private func applyInsets() {
        // Keep the feed pinned to the bottom through padding changes (keyboard
        // rise, composer growth). Judge "was at bottom" BEFORE the padding
        // mutates — measured after, the gap equals the padding just added and
        // the check always fails, stranding the newest message under the bars.
        let js = """
        (function(){
          var f = document.getElementById('feed');
          var atBottom = f && (f.scrollHeight - f.scrollTop - f.clientHeight < 200);
          var r = document.documentElement.style;
          r.setProperty('--native-top-inset','\(Int(topInset))px');
          r.setProperty('--native-bottom-inset','\(Int(bottomInset))px');
          if (atBottom) requestAnimationFrame(function(){ f.scrollTop = f.scrollHeight; });
        })()
        """
        webView?.evaluateJavaScript(js)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyInsets()
    }

    // Whether the web composer currently has a photo staged. Drives the native send
    // button so an image-only message can be sent. Kept in sync by the "lchat" handler.
    @Published var attachmentStaged = false

    // A user-facing problem reported by the web layer (upload/stage failure). ChatView
    // surfaces it as an alert, then clears it — so an attachment never just vanishes.
    @Published var lastError: String?

    // Forwards typed text to chat.js's window.lchatNative.sendText. JSON-encoding the
    // string safely escapes quotes/newlines/unicode before it crosses into JS. The
    // completion reports whether the web layer accepted it (socket open, hook present,
    // something to send), so the caller knows whether to clear its field.
    func sendText(_ text: String, completion: @escaping (Bool) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let webView,
              let data = try? JSONSerialization.data(withJSONObject: [trimmed]),
              let arg = String(data: data, encoding: .utf8) else { return completion(false) }
        webView.evaluateJavaScript("window.lchatNative ? window.lchatNative.sendText(\(arg)[0]) : false") { result, _ in
            completion((result as? Bool) ?? false)
        }
    }

    // Hands photo bytes to chat.js's window.lchatNative.stageAttachment, which uploads
    // + encrypts + previews it. Fire-and-forget: staging runs async in JS and reports
    // back via the "lchat" handler ({staged:true} on success, {error} on failure).
    func stageAttachment(_ data: Data, name: String, type: String?) {
        guard let webView else {
            lastError = "Internal error: the chat view isn’t ready."
            return
        }
        let payload: [String: Any] = [
            "b64": data.base64EncodedString(),
            "name": name,
            "type": type ?? "application/octet-stream",
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let arg = String(data: json, encoding: .utf8) else {
            lastError = "Couldn’t prepare that attachment."
            return
        }
        let js = "(function(){ if (!window.lchatNative) return 'no-bridge'; window.lchatNative.stageAttachment(\(arg)); return 'ok'; })()"
        webView.evaluateJavaScript(js) { [weak self] result, err in
            if let err = err {
                self?.lastError = "Couldn’t attach that: \(err.localizedDescription)"
            } else if (result as? String) == "no-bridge" {
                self?.lastError = "The chat isn’t ready yet. Try again in a moment."
            }
        }
    }

    // chat.js posts {staged: Bool} whenever a photo is staged or cleared, and
    // {error: String} when an upload/stage fails. Both arrive on the one "lchat" handler.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "lchat", let body = message.body as? [String: Any] else { return }
        if let staged = body["staged"] as? Bool { attachmentStaged = staged }
        if let err = body["error"] as? String { lastError = err }
    }
}

// WKWebView host for one thread's feed. Loads the instance origin (`/`) and injects
// window.__lchatEmbed at documentStart with the material chat.js needs to render this
// one thread: the device token, our screen name + user id, the thread id, and the
// already-unwrapped thread key (plus the instance key for avatars, if we have it).
struct ChatFeedWebView: UIViewRepresentable {
    let instance: SavedInstance
    let thread: Thread
    let myUserId: String
    let instanceKeyB64: String?
    let origin: URL
    let bridge: WebBridge

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        if let script = bootScript() {
            cfg.userContentController.addUserScript(script)
        }
        cfg.userContentController.add(bridge, name: "lchat")
        let web = WKWebView(frame: .zero, configuration: cfg)
        bridge.webView = web
        web.navigationDelegate = bridge
        // The shell owns the insets (they ride in as CSS vars) — don't let WebKit
        // add its own on top when the webview runs full-bleed.
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) { web.isInspectable = true }
        #endif
        web.load(URLRequest(url: origin))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    // Runs before any page script: hand chat.js the embed seed for this thread. Only
    // the thread key crosses over — never the user private key.
    private func bootScript() -> WKUserScript? {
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
        // json is a JSON object literal (valid JS). Assigning it as the flag means
        // chat.js both detects embed mode and reads the seed from one global.
        let js = "window.__lchatEmbed = \(json);"
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}

// Liquid Glass on iOS 26, thin material below — one modifier so every floating
// element falls back the same way.
extension View {
    @ViewBuilder func floatingGlass<S: InsettableShape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.5))
        }
    }
}

// The nav bar over a full-bleed feed: iOS 26 draws its own Liquid Glass; older
// systems need the material made explicit or the bar renders clear over the
// webview.
struct GlassNavigationBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content
                .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
    }
}
