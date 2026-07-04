import SwiftUI
import WebKit
import VisionKit
import AVFoundation

// Add a workspace: paste a new-format invite link (`https://…/join/<slug>#<T>`), then
// let the web join flow do the keypair work. The join runs in a one-shot WKWebView
// (join.js): it derives the invite secret, generates the user keypair (or unwraps a
// shipped one for an add-device link), registers the public key and claims a device
// token — then hands {token, name, userPub, userPriv} back to us via the bridge. We
// store the private key in the Keychain (SavedInstance) and never send it anywhere.
//
// Keeping join in the web layer means the keypair + invite crypto lives in one place
// (crypto.js); native only persists the result.
// Language + behaviour match the Mac app's AddChatView: it's "Add a chat" (never
// "workspace"), and the link is added as soon as the pasted text is valid — no
// button to press.
struct AddInstanceView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var link = ""
    @State private var joinURL: URL?
    @State private var origin = ""
    @State private var error: String?
    @State private var pending: Task<Void, Never>?
    // A valid link resolves to a branded confirmation ("You're joining <Name>",
    // with the server's photo when it has one) before the web join flow opens.
    @State private var confirming = false
    @State private var serverName = ""
    @State private var serverPhoto: Data?
    @State private var brandingTask: Task<Void, Never>?
    #if !targetEnvironment(macCatalyst)
    @State private var showScanner = false
    #endif

    // A link handed to us by the OS (custom scheme / universal link) — seeded into
    // the paste field on appear so it runs the exact same validate/debounce/start
    // path as a manual paste.
    var initialLink: String = ""

    // Called after the new chat is added, so the caller can select it (and show
    // its threads straight away).
    var onAdded: (SavedInstance) -> Void = { _ in }

    var body: some View {
        NavigationStack {
            Group {
                if let joinURL {
                    JoinWebView(url: joinURL, onJoined: complete, onError: { msg in
                        error = msg
                        self.joinURL = nil
                    })
                } else if confirming {
                    confirmCard
                } else {
                    pasteForm
                }
            }
            .navigationTitle("Add a chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
            }
        }
        // Assigning fires the field's onChange, so an OS-opened link takes the
        // same debounce → start() route as a paste (no second code path).
        .onAppear {
            if link.isEmpty, !initialLink.isEmpty { link = initialLink }
        }
    }

    private var pasteForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    step(1, "Ask for an invite link, or in an existing chat open the **⋮** menu and choose **Add a device**.")
                    step(2, "Paste the link here — it's added as soon as it's valid.")
                }

                TextField("https://…/join/…", text: $link, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onChange(of: link) { _, new in
                        // Auto-start once the text is a valid link — but debounced:
                        // a fragment is "valid" from its first character, so starting
                        // on the spot mid-typing would fire with a truncated secret.
                        pending?.cancel()
                        guard parseJoinLink(new) != nil else { return }
                        pending = Task {
                            try? await Task.sleep(for: .milliseconds(500))
                            if !Task.isCancelled { prepareConfirm() }
                        }
                    }

                if let error {
                    Text(error).font(.callout).foregroundStyle(.red)
                } else if !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Only nag once they've typed something that isn't (yet) a link.
                    Label("That doesn't look like an invite link yet.", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                #if !targetEnvironment(macCatalyst)
                if DataScannerViewController.isSupported {
                    Button {
                        error = nil
                        showScanner = true
                    } label: {
                        Label("Scan QR code", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.bordered)
                }
                #endif
            }
            .padding()
        }
        #if !targetEnvironment(macCatalyst)
        .fullScreenCover(isPresented: $showScanner) {
            QRScanSheet(onScanned: handleScanned)
        }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    // A scanned QR code carries the same invite link a paste would — route it
    // through the identical validation/start path so both entry points behave alike.
    private func handleScanned(_ payload: String) {
        link = payload
        guard parseJoinLink(payload) != nil else {
            error = "That QR code doesn't look like an invite link."
            return
        }
        prepareConfirm()
    }
    #endif

    private func step(_ n: Int, _ markdown: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n).")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text((try? AttributedString(markdown: markdown)) ?? AttributedString(markdown))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    // A valid link → a branded confirmation card. The card is populated instantly
    // (host as a placeholder name) and enriched with the real name + photo when the
    // public branding fetch returns — a failed fetch just leaves the placeholder,
    // so an unreachable/plain instance can still be joined.
    private func prepareConfirm() {
        error = nil
        guard let parsed = parseJoinLink(link), let url = URL(string: parsed.origin) else { return }
        origin = parsed.origin
        serverName = url.host ?? parsed.origin
        serverPhoto = nil
        confirming = true
        brandingTask?.cancel()
        brandingTask = Task {
            let api = LChatAPI(baseURL: url, token: "")
            let info = await api.serverInfo()
            if Task.isCancelled { return }
            serverName = info.name
            if info.hasAvatar {
                let data = await api.serverAvatar()
                if Task.isCancelled { return }
                serverPhoto = data
            }
        }
    }

    private var confirmCard: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            serverBadge
            Text("You're joining").font(.callout).foregroundStyle(.secondary)
            Text(serverName).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            Button {
                start() // proceed to the web join flow (pick a screen name)
            } label: {
                Text("Join").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button("Use a different link") {
                brandingTask?.cancel()
                confirming = false
                serverPhoto = nil
                link = ""
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(24)
    }

    @ViewBuilder private var serverBadge: some View {
        if let data = serverPhoto, let ui = UIImage(data: data) {
            Image(uiImage: ui).resizable().scaledToFill()
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.accentColor.opacity(0.15))
                .frame(width: 84, height: 84)
                .overlay(
                    Text(firstLetter(serverName))
                        .font(.largeTitle.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                )
        }
    }

    private func firstLetter(_ s: String) -> String {
        s.first.map { String($0).uppercased() } ?? "?"
    }

    private func start() {
        error = nil
        guard let parsed = parseJoinLink(link) else { return }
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

// parseJoinLink (validation + origin extraction) lives in InviteLink.swift,
// shared with the Mac target and the standalone parser test.

// Hosts join.js with window.__lchatEmbed set, so it posts the resolved identity back
// on the "lchat" handler instead of navigating to "/".
struct JoinWebView: UIViewRepresentable {
    let url: URL
    let onJoined: (JoinedIdentity) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onJoined: onJoined, onError: onError) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // One-shot webview: never inherit (or leave behind) web sessions. With the
        // shared default store, a previous join's localStorage session makes join.js
        // take its "already a member on this device" shortcut and silently consume
        // the invite as that old identity — the native shell owns identities, not
        // the webview.
        cfg.websiteDataStore = .nonPersistent()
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

// DataScannerViewController is unavailable on Mac Catalyst; the Mac app has its
// own AddChatView anyway, so QR scanning is iOS/iPadOS only.
#if !targetEnvironment(macCatalyst)

// Full-screen camera view presented from AddInstanceView's "Scan QR code" button.
// Wraps the scanner with a Cancel bar since DataScannerViewController has no chrome
// of its own. Camera authorization is requested up front — DataScannerViewController
// doesn't reliably surface the system permission prompt itself, and silently starting
// it pre-authorization just shows a dead, empty camera view.
private struct QRScanSheet: View {
    let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var authorized: Bool?

    var body: some View {
        ZStack(alignment: .top) {
            switch authorized {
            case true:
                QRScannerView(onScanned: { payload in
                    dismiss()
                    onScanned(payload)
                })
                .ignoresSafeArea()
            case false:
                cameraDeniedMessage
            case nil:
                Color.black.ignoresSafeArea()
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .foregroundStyle(.white)
                Spacer()
            }
            .padding()
            .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
        }
        .task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: authorized = true
            case .notDetermined: authorized = await AVCaptureDevice.requestAccess(for: .video)
            default: authorized = false
            }
        }
    }

    private var cameraDeniedMessage: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.fill")
                .font(.largeTitle)
                .foregroundStyle(.white)
            Text("Camera access is off")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Turn it on in Settings to scan an invite QR code.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            Button("Open Settings") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 8)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }
}

// VisionKit's live camera scanner, restricted to QR payloads — we only want the
// invite-link URL text out of the frame, not general barcode/text recognition.
private struct QRScannerView: UIViewControllerRepresentable {
    let onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {
        guard !vc.isScanning else { return }
        try? vc.startScanning()
    }

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) {
        vc.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onScanned: onScanned) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onScanned: (String) -> Void
        private var done = false

        init(onScanned: @escaping (String) -> Void) {
            self.onScanned = onScanned
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done, case let .barcode(barcode) = addedItems.first, let payload = barcode.payloadStringValue else { return }
            done = true
            onScanned(payload)
        }
    }
}

#endif
