import SwiftUI

// Add a chat: paste an invite link + pick a screen name. The link carries the
// secret key in its #fragment; we validate it on-device and never send it
// anywhere. Presented as a sheet from the chat list.
struct AddChatView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var name = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Paste the invite link you were sent. It contains a secret key that stays on this device.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Invite link").font(.subheadline.weight(.semibold))
                        TextField("https://…/join/…", text: $link, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .onChange(of: link) { _, _ in prefillName() }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Your screen name").font(.subheadline.weight(.semibold))
                        TextField("e.g. Sam", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }

                    if let error {
                        Text(error).font(.callout).foregroundStyle(.red)
                    }

                    Button(action: add) {
                        if busy { ProgressView() } else { Text("Add chat").frame(maxWidth: .infinity) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(busy)
                }
                .padding()
            }
            .navigationTitle("Add chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    // Fill the name field from the invite's label, once, if it's still empty.
    private func prefillName() {
        guard name.isEmpty, let p = LChatAPI.parseInvite(link) else { return }
        Task {
            if let info = try? await LChatAPI.inviteInfo(baseURL: p.baseURL, token: p.token),
               let label = info.label, !label.isEmpty, name.isEmpty {
                name = label
            }
        }
    }

    private func add() {
        error = nil
        let trimmedLink = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let screenName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        guard !screenName.isEmpty else {
            error = "Please enter a screen name."
            return
        }

        // Legacy `#k=` link: the key rides in the URL, so validate and claim natively.
        if let p = LChatAPI.parseInvite(trimmedLink) {
            guard (try? GroupKey(base64url: p.keyB64)) != nil else {
                error = "This link's secret key is malformed."
                return
            }
            busy = true
            Task {
                defer { busy = false }
                guard let info = try? await LChatAPI.inviteInfo(baseURL: p.baseURL, token: p.token) else {
                    error = "Couldn't reach the server. Try again."
                    return
                }
                guard info.ok else {
                    error = (info.revoked == true) ? "This invite was turned off." : "This invite link is invalid."
                    return
                }
                await LChatAPI.claim(baseURL: p.baseURL, token: p.token)
                app.add(url: trimmedLink, name: screenName)
                dismiss()
            }
            return
        }

        // New-format (server-blind) link: the key isn't in the URL — it's fetched
        // and unwrapped by the web join flow inside the WKWebView. We can't validate
        // or claim it natively, so save the link (carrying the name so the web join
        // is promptless) and open it; the webview does the rest.
        guard let joinURL = newInviteURL(trimmedLink, name: screenName) else {
            error = "That doesn't look like a valid invite link."
            return
        }
        app.add(url: joinURL, name: screenName)
        dismiss()
    }

    // Validate a new-format `/join/<slug>#<T>` link and append `~<name>` so join.js
    // signs in without re-prompting. Returns nil if it isn't a usable join link.
    private func newInviteURL(_ link: String, name: String) -> String? {
        guard let c = URLComponents(string: link),
              let scheme = c.scheme, scheme == "http" || scheme == "https",
              c.host != nil, c.path.contains("/join/"),
              let frag = c.fragment, !frag.isEmpty, !frag.contains("k=")
        else { return nil }
        if frag.contains("~") { return link } // already carries a name
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
        return "\(link)~\(encoded)"
    }
}
