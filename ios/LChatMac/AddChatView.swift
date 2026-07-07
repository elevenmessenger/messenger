import LChatCore
import SwiftUI

// Add a chat by pasting an invite link. As soon as the pasted text looks like a
// valid invite link it's added automatically — no "Add" button to press. The link
// is loaded verbatim by the webview (its #fragment secret never leaves the device),
// and the web join flow is where you pick your screen name.
struct AddChatView: View {
    @EnvironmentObject var app: MacAppState
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @FocusState private var focused: Bool
    // A valid link resolves to a branded confirmation ("You're joining <Name>",
    // with the server's photo when it has one) before the chat is added.
    @State private var confirming = false
    @State private var serverName = ""
    @State private var serverPhoto: Data?
    @State private var brandingTask: Task<Void, Never>?

    var body: some View {
        Group {
            if confirming { confirmCard } else { pasteForm }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { focused = true }
    }

    private var pasteForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a chat").font(.title2.weight(.semibold))

            VStack(alignment: .leading, spacing: 10) {
                step(1, "In an existing chat, open the **⋮** menu and choose **Add a device**.")
                step(2, "Paste the link here — you'll confirm the chat before joining.")
            }

            TextField("https://…/join/…", text: $link)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onChange(of: link) { _, new in
                    if !confirming, isValidInvite(new) { prepareConfirm(new) }
                }

            // Only nag once they've typed something that isn't (yet) a link.
            if !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isValidInvite(link) {
                Label("That doesn't look like an invite link yet.", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private var confirmCard: some View {
        VStack(spacing: 16) {
            serverBadge
            Text("You're joining").font(.callout).foregroundStyle(.secondary)
            Text(serverName).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            HStack {
                Button("Use a different link") {
                    brandingTask?.cancel()
                    confirming = false
                    serverPhoto = nil
                    link = ""
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Join") {
                    app.add(url: link.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder private var serverBadge: some View {
        if let data = serverPhoto, let ns = NSImage(data: data) {
            Image(nsImage: ns).resizable().scaledToFill()
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.accentColor.opacity(0.15))
                .frame(width: 72, height: 72)
                .overlay(
                    Text(firstLetter(serverName))
                        .font(.largeTitle.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                )
        }
    }

    // A valid link → a branded confirmation. Populated instantly (host as a
    // placeholder name) and enriched with the real name + photo when the public
    // branding fetch returns; a failed fetch leaves the placeholder, so a plain or
    // unreachable instance can still be joined.
    private func prepareConfirm(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let originURL = originOf(trimmed) else { return }
        confirming = true // set first so the link reassignment below can't recurse
        link = trimmed
        serverName = originURL.host ?? trimmed
        serverPhoto = nil
        brandingTask?.cancel()
        brandingTask = Task {
            let api = LChatAPI(baseURL: originURL, token: "")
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

    // The bare origin (scheme://host[:port]) of an invite link — where the public
    // branding endpoints live.
    private func originOf(_ raw: String) -> URL? {
        guard let c = URLComponents(string: raw), let scheme = c.scheme, let host = c.host
        else { return nil }
        var out = "\(scheme)://\(host)"
        if let port = c.port { out += ":\(port)" }
        return URL(string: out)
    }

    private func firstLetter(_ s: String) -> String {
        s.first.map { String($0).uppercased() } ?? "?"
    }

    private func step(_ n: Int, _ markdown: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n).")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text(md(markdown))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private func md(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s)) ?? AttributedString(s)
    }
}

// A valid invite link for either format: https(s)://host/join/<token>#<secret>.
// The secret may carry the "e1." app-hint prefix or not (older links) — both pass.
// (Legacy links carry `#k=<key>`; new-format ones a one-time secret — we accept
// both, so this can't rely on parseInvite, which only matches legacy `#k=`.)
// File-scope so the app's onOpenURL handler validates with the same logic.
func isValidInvite(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let c = URLComponents(string: s),
          let scheme = c.scheme, scheme == "http" || scheme == "https",
          let host = c.host, !host.isEmpty,
          let frag = c.fragment, !frag.isEmpty
    else { return false }
    let segments = c.path.split(separator: "/").map(String.init)
    guard let j = segments.firstIndex(of: "join"), j + 1 < segments.count,
          !segments[j + 1].isEmpty
    else { return false }
    return true
}
