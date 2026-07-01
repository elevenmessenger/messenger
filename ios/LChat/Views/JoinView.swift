import SwiftUI
import WebKit

// Add a workspace: paste a new-format invite link (`https://…/join/<slug>#<T>`), then
// let the web join flow do the keypair work. The join runs in a one-shot WKWebView
// (join.js): it derives the invite secret, generates the user keypair (or unwraps a
// shipped one for an add-device link), registers the public key and claims a device
// token — then hands {token, name, userPub, userPriv} back to us via the bridge. We
// store the private key in the Keychain (SavedInstance) and never send it anywhere.
//
// Keeping join in the web layer means the keypair + invite crypto lives in one place
// (crypto.js); native only persists the result.
struct AddInstanceView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var link = ""
    @State private var joinURL: URL?
    @State private var origin = ""
    @State private var error: String?

    // Called after the new workspace is added, so the caller can select it (and show
    // its chats straight away).
    var onAdded: (SavedInstance) -> Void = { _ in }

    var body: some View {
        NavigationStack {
            Group {
                if let joinURL {
                    JoinWebView(url: joinURL, onJoined: complete, onError: { msg in
                        error = msg
                        self.joinURL = nil
                    })
                } else {
                    pasteForm
                }
            }
            .navigationTitle("Add workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private var pasteForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Paste the invite link you were sent. It carries a secret that sets up your keys on this device — the secret is never sent to the server.")
                    .font(.callout).foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Invite link").font(.subheadline.weight(.semibold))
                    TextField("https://…/join/…", text: $link, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                if let error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }

                Button(action: start) { Text("Continue").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .padding()
        }
    }

    private func start() {
        error = nil
        guard let parsed = parseJoinLink(link) else {
            error = "That doesn't look like a valid invite link."
            return
        }
        origin = parsed.origin
        joinURL = parsed.joinURL
    }

    private func complete(_ joined: JoinedIdentity) {
        let inst = SavedInstance(
            origin: origin,
            deviceToken: joined.token,
            screenName: joined.name,
            userPub: joined.userPub,
            userPriv: joined.userPriv
        )
        app.add(inst)
        onAdded(inst)
        dismiss()
    }
}

// The fields the web join flow hands back.
struct JoinedIdentity {
    let token: String
    let name: String
    let userPub: String
    let userPriv: String
}

// Validate a new-format `/join/<slug>#<T>` link and reduce it to (origin, joinURL).
// Legacy `#k=` links are rejected — this client targets only the keypair model.
func parseJoinLink(_ raw: String) -> (origin: String, joinURL: URL)? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let c = URLComponents(string: trimmed),
          let scheme = c.scheme, let host = c.host,
          scheme == "http" || scheme == "https",
          c.path.contains("/join/"),
          let frag = c.fragment, !frag.isEmpty, !frag.contains("k="),
          let joinURL = URL(string: trimmed)
    else { return nil }
    var o = URLComponents()
    o.scheme = scheme
    o.host = host
    o.port = c.port
    guard let origin = o.url else { return nil }
    return (origin.absoluteString, joinURL)
}

// Hosts join.js with window.__lchatEmbed set, so it posts the resolved identity back
// on the "lchat" handler instead of navigating to "/".
struct JoinWebView: UIViewRepresentable {
    let url: URL
    let onJoined: (JoinedIdentity) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onJoined: onJoined, onError: onError) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let flag = WKUserScript(source: "window.__lchatEmbed = true;",
                                injectionTime: .atDocumentStart, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(flag)
        cfg.userContentController.add(context.coordinator, name: "lchat")
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) { web.isInspectable = true }
        #endif
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let onJoined: (JoinedIdentity) -> Void
        let onError: (String) -> Void
        private var done = false

        init(onJoined: @escaping (JoinedIdentity) -> Void, onError: @escaping (String) -> Void) {
            self.onJoined = onJoined
            self.onError = onError
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !done, message.name == "lchat",
                  let body = message.body as? [String: Any],
                  let j = body["joined"] as? [String: Any],
                  let token = j["token"] as? String,
                  let name = j["name"] as? String,
                  let pub = j["userPub"] as? String,
                  let priv = j["userPriv"] as? String
            else { return }
            done = true
            onJoined(JoinedIdentity(token: token, name: name, userPub: pub, userPriv: priv))
        }
    }
}
