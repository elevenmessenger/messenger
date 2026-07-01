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
        VStack(spacing: 0) {
            if let url = instance.baseURL {
                ChatFeedWebView(instance: instance, thread: thread, myUserId: myUserId,
                                instanceKeyB64: instanceKeyB64, origin: url, bridge: bridge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                composer
            } else {
                ContentUnavailableView("Can't open this chat", systemImage: "exclamationmark.triangle",
                                       description: Text("This workspace's address is invalid."))
            }
        }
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

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button { presentAfterMenu { showPhotos = true } } label: { Label("Photo Library", systemImage: "photo") }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 32, height: 32)
                    .background(Color(.secondarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)

            ComposerField(
                text: $text,
                focused: $composerFocused,
                placeholder: "Message",
                sendOnReturn: isMac,
                onSend: { if canSend { send() } }
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5))

            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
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
final class WebBridge: NSObject, ObservableObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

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
