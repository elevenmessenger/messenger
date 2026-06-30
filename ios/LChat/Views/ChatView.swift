import SwiftUI
import WebKit
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// Webview spike (hybrid): the message *feed* is the web client (chat.js) running
// in a WKWebView — so styling and how messages render ship for free — while the
// native shell keeps the title bar and composer for a native feel.
//
// The webview loads in "embed" mode (window.__lchatEmbed): chat.js hides its own
// header + composer and goes full-width, leaving just the feed. The native
// composer forwards typed text to chat.js's send() via window.lchatNative, so all
// encryption + WebSocket logic stays in one place (the web layer).
//
// E2E is preserved: the Keychain (ChatsStore) stays the source of truth for keys,
// and ChatWebView seeds this chat's key into the page's localStorage so crypto
// runs in chat.js — the key is never transmitted; the server sees only ciphertext.
//
// Attachments: the native + button (and drag-drop onto the feed) stage a photo/
// file into the web composer's preview — shown just above the native composer —
// to be sent with the next message. All upload/encrypt stays in the web layer.
//
// Deferred follow-ups: reply/edit banners (replying still works by tapping a
// bubble in the feed), the web menu's rename/notifications, and unread-badge sync
// on close.
struct ChatView: View {
    @EnvironmentObject var app: AppState
    @StateObject private var bridge = WebBridge()

    @State private var groupName: String?
    @State private var text = ""
    @State private var composerFocused = false
    @State private var showLeave = false
    @State private var showPhotos = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var attachError: String?

    let chat: SavedChat

    private var isMac: Bool { ProcessInfo.processInfo.isMacCatalystApp }

    // The chat's own name (group name), fetched from the server; falls back to the
    // host until it loads (and before a new-format chat is claimed, when there's no
    // session yet). This is the title — not the URL/host.
    private var title: String { groupName ?? chat.session?.baseURL.host ?? chat.origin?.host ?? "lchat" }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bridge.attachmentStaged
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if chat.loadURL != nil {
                    // The webview loads `/` (seeded) for a known session, or the
                    // `/join/…` link for an unclaimed new-format invite (the web
                    // claims + unwraps it, then hands the session back to us).
                    ChatWebView(chat: chat, bridge: bridge)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    composer
                } else {
                    ContentUnavailableView(
                        "Can't open this chat",
                        systemImage: "exclamationmark.triangle",
                        description: Text("The saved invite link is malformed.")
                    )
                }
            }
            .navigationTitle(isMac ? "" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarMenu }
            .onAppear { if isMac { composerFocused = true } }
            .background(EdgeSwipeBack { goBack() })
            #if targetEnvironment(macCatalyst)
            .background(MacWindowTitle(title: title))
            #endif
        }
        // Re-fetch when a new-format invite becomes claimed (token appears), since
        // the group-name lookup needs the session's token.
        .task(id: chat.claimedToken) { await loadGroupName() }
        .confirmationDialog("Leave this chat?", isPresented: $showLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { leaveChat() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes it from this device. You'll need the invite link to rejoin.")
        }
        .alert(
            "Couldn’t attach that",
            isPresented: Binding(get: { attachError != nil }, set: { if !$0 { attachError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachError ?? "")
        }
        // The web layer reports upload/stage problems back through the bridge; show
        // them rather than letting an attachment silently vanish.
        .onChange(of: bridge.lastError) { _, msg in
            if let msg { attachError = msg; bridge.lastError = nil }
        }
        // The webview's join flow resolved a new-format invite — persist the
        // session so future opens skip the join screen.
        .onChange(of: bridge.joinedSession) { _, joined in
            if let joined {
                app.resolveSession(token: joined.token, key: joined.key, name: joined.name, for: chat)
                bridge.joinedSession = nil
            }
        }
    }

    // Toggling a picker's isPresented binding directly inside a Menu action races
    // with the menu's own dismissal (the picker can fail to appear on Mac Catalyst).
    // Defer the toggle until after the menu has gone.
    private func presentAfterMenu(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: action)
    }

    // MARK: Composer (native input, web send)

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // Attach a photo or file. The bytes are uploaded + encrypted by the web
            // layer (one crypto path) and staged in the preview above the composer,
            // to be sent with the next message — same path as a drag-drop.
            Menu {
                Button { presentAfterMenu { showPhotos = true } } label: { Label("Photo Library", systemImage: "photo") }
                Button { presentAfterMenu { pickDocument() } } label: { Label("Choose File…", systemImage: "doc") }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 32, height: 32)
                    .background(Color(.secondarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)

            // A rounded, grey, growing field reads as a native chat composer. On the
            // Mac a bare Return sends and Shift+Return inserts a newline (handled in
            // ComposerField at the UITextView level).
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
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
        .photosPicker(isPresented: $showPhotos, selection: $pickerItem, matching: .images)
        .onChange(of: pickerItem) { _, item in stagePhoto(item) }
    }

    // Present UIKit's document picker directly. SwiftUI's .fileImporter does not
    // reliably fire its completion on Mac Catalyst (the picker opens, you choose a
    // file, and nothing comes back), so we drive UIDocumentPickerViewController and
    // its delegate ourselves — that path is reliable.
    private func pickDocument() {
        presentDocumentPicker { url in
            if let url { stageFile(url) }
        }
    }

    @ToolbarContentBuilder
    private var toolbarMenu: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { goBack() } label: {
                Image(systemName: "chevron.backward")
            }
            .accessibilityLabel("All chats")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button(role: .destructive) { showLeave = true } label: {
                    Label("Leave chat", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    // MARK: Actions

    private func send() {
        bridge.sendText(text) { sent in
            // Only clear on success: if the socket wasn't ready, keep the text so
            // nothing is lost and the user can retry.
            if sent { text = "" }
            // Keep focus so you can fire off several messages without re-tapping
            // the field; the send button resigns first responder, so re-assert.
            composerFocused = true
        }
    }

    // Hand picked bytes to the web layer to encrypt, upload and stage. The web
    // composer shows an "Uploading…" preview (above this composer) and then the
    // staged chip. Fire-and-forget: success/failure comes back via the bridge.
    private func upload(data: Data, name: String, type: String?) {
        bridge.stageAttachment(data, name: name, type: type)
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
                upload(data: data, name: "image.jpg", type: "image/jpeg")
            } catch {
                attachError = "Couldn’t read that photo: \(error.localizedDescription)"
            }
        }
    }

    private func stageFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            upload(data: data, name: url.lastPathComponent, type: type)
        } catch {
            attachError = "Couldn’t read that file: \(error.localizedDescription)"
        }
    }

    private func loadGroupName() async {
        guard let s = chat.session else { return }
        let name = await LChatAPI(baseURL: s.baseURL, token: s.token).groupName()
        groupName = name
    }

    private func goBack() {
        app.close(lastSeenId: chat.lastSeenId)
    }

    private func leaveChat() {
        app.remove(chat)
        app.current = nil
    }
}

// Holds a reference to the live WKWebView so the native composer can drive the
// web client's send() path, and receives staged-attachment state + errors back.
final class WebBridge: NSObject, ObservableObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

    // Whether the web composer currently has an attachment staged (from the native
    // + button or a drag-drop onto the feed). Drives the native send button so an
    // image-only message can be sent. Kept in sync by the "lchat" message handler.
    @Published var attachmentStaged = false

    // A user-facing problem reported by the web layer (upload/stage failure) or by
    // the bridge call itself. ChatView surfaces it as an alert, then clears it —
    // so an attachment never just silently disappears.
    @Published var lastError: String?

    // Forwards typed text to chat.js's window.lchatNative.sendText. JSON-encoding
    // the string safely escapes quotes/newlines/unicode before it crosses into JS.
    // Empty text is allowed (the web side sends it only if an attachment is staged).
    // The completion reports whether the web layer accepted it (socket open, hook
    // present, something to send), so the caller knows whether to clear its field.
    func sendText(_ text: String, completion: @escaping (Bool) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let webView,
              let data = try? JSONSerialization.data(withJSONObject: [trimmed]),
              let arg = String(data: data, encoding: .utf8) else { return completion(false) }
        // arg is `["the text"]`; pass element 0 to the hook. The `?:` yields false
        // if the hook isn't installed yet, so an early send is reported as not sent.
        webView.evaluateJavaScript("window.lchatNative ? window.lchatNative.sendText(\(arg)[0]) : false") { result, _ in
            completion((result as? Bool) ?? false)
        }
    }

    // Hands attachment bytes to chat.js's window.lchatNative.stageAttachment, which
    // uploads + encrypts + previews it (same path as a drag-drop). Uses
    // evaluateJavaScript — the same call the text send uses, which reliably reaches
    // window.lchatNative here; callAsyncJavaScript silently did nothing on Catalyst.
    // Fire-and-forget: staging runs async in JS and reports back via the "lchat"
    // message handler ({staged:true} on success, {error} on failure). We only flag
    // the kickoff problems (no hook yet, or a JS error) synchronously here.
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
        // arg is a JSON object literal (valid JS). Return a sentinel so a missing
        // hook is distinguishable from a successful kickoff (the upload itself
        // reports completion/failure asynchronously via the message handler).
        let js = "(function(){ if (!window.lchatNative) return 'no-bridge'; window.lchatNative.stageAttachment(\(arg)); return 'ok'; })()"
        webView.evaluateJavaScript(js) { [weak self] result, err in
            if let err = err {
                self?.lastError = "Couldn’t attach that: \(err.localizedDescription)"
            } else if (result as? String) == "no-bridge" {
                self?.lastError = "The chat isn’t ready yet. Try again in a moment."
            }
        }
    }

    // A session the web join flow resolved for a new-format invite, for the view to
    // persist. Equatable so .onChange fires.
    struct JoinedSession: Equatable {
        let token: String
        let key: String
        let name: String
    }
    @Published var joinedSession: JoinedSession?

    // chat.js posts {staged: Bool} whenever an attachment is staged or cleared
    // (picker, drag-drop, send, or the preview's remove button) and {error: String}
    // when an upload/stage fails. join.js posts {joined: {token,key,name}} after it
    // claims + unwraps a new-format invite. All arrive on the one "lchat" handler.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "lchat", let body = message.body as? [String: Any] else { return }
        if let staged = body["staged"] as? Bool { attachmentStaged = staged }
        if let err = body["error"] as? String { lastError = err }
        if let j = body["joined"] as? [String: Any],
           let token = j["token"] as? String, let key = j["key"] as? String, let name = j["name"] as? String {
            joinedSession = JoinedSession(token: token, key: key, name: name)
        }
    }
}

// WKWebView host for one chat's message feed.
//
// When we already have the session (legacy `#k=` link, or a new-format invite we
// claimed earlier), we load the origin root (`/`) and seed the session into
// localStorage before any page script runs, so chat.js renders the feed directly
// (no join prompt).
//
// For an unclaimed new-format invite we have no key, so we load the saved
// `/join/<slug>#<T>` link instead: join.js claims it, unwraps the server-stored
// key, stores the session in localStorage, hands it back to us (the "lchat"
// message handler) and redirects to `/`. Either way the embed flag is set.
//
// The default (persistent) data store means this storage and chat.js's cached
// state survive between opens. Each chat is its own origin (per-instance
// subdomain), so the browser partitions their storage automatically.
struct ChatWebView: UIViewRepresentable {
    let chat: SavedChat
    let bridge: WebBridge

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        if let script = bootScript() {
            cfg.userContentController.addUserScript(script)
        }
        // Receive staged-attachment state + the resolved join session from the web
        // (window.webkit.messageHandlers.lchat).
        cfg.userContentController.add(bridge, name: "lchat")
        let web = WKWebView(frame: .zero, configuration: cfg)
        bridge.webView = web
        // In debug builds, let Safari's Web Inspector attach to the feed
        // (Develop ▸ device ▸ this view) so the web console is reachable.
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) { web.isInspectable = true }
        #endif
        // session present → origin `/` (seeded); else the `/join/…` link.
        if let url = chat.loadURL { web.load(URLRequest(url: url)) }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    // Runs before any page script: marks this as the native embed (so chat.js/join.js
    // hide the web header/composer, expose the send hook, and use the native join
    // path) and — when we have a session — seeds it into localStorage so chat.js
    // renders directly. For an unclaimed new-format invite there's no session to
    // seed; join.js establishes it.
    private func bootScript() -> WKUserScript? {
        var js = "window.__lchatEmbed = true;"
        if let session = chat.session {
            let payload = ["token": session.token, "key": session.keyB64, "name": session.name]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let objJSON = String(data: data, encoding: .utf8) {
                // objJSON is a JSON object literal (valid JS); JSON.stringify turns it
                // back into the string chat.js JSON.parses, sidestepping manual
                // escaping of a screen name that might contain quotes.
                js += "\ntry { localStorage.setItem('lchat_session', JSON.stringify(\(objJSON))); } catch (e) {}"
            }
        }
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}

// Presents UIKit's document picker directly (SwiftUI's .fileImporter doesn't fire
// its completion on Mac Catalyst). asCopy:true hands back a readable temp copy, so
// the caller can read bytes without the security-scoped-resource dance.
@MainActor
private func presentDocumentPicker(onPick: @escaping (URL?) -> Void) {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    picker.allowsMultipleSelection = false
    let delegate = DocumentPickerDelegate(onPick: onPick)
    picker.delegate = delegate
    guard let presenter = topViewController() else {
        onPick(nil)
        return
    }
    presenter.present(picker, animated: true)
}

// Walks to the front-most view controller of the active foreground scene to present
// from. Catalyst exposes a single UIWindowScene.
@MainActor
private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    guard var top = scene?.keyWindow?.rootViewController
            ?? scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
            ?? scene?.windows.first?.rootViewController else { return nil }
    while let presented = top.presentedViewController { top = presented }
    return top
}

// UIDocumentPickerDelegate whose callbacks reliably fire on Catalyst. It retains
// itself until a callback lands (the picker only holds the delegate weakly).
private final class DocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let onPick: (URL?) -> Void
    private var selfRef: DocumentPickerDelegate?

    init(onPick: @escaping (URL?) -> Void) {
        self.onPick = onPick
        super.init()
        selfRef = self
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        onPick(urls.first)
        selfRef = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onPick(nil)
        selfRef = nil
    }
}
