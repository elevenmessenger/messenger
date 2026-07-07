import LChatCore
import SwiftUI

// 🤖 Invite a brand-new person straight into a DM (the web's inviteSomeone,
// natively): type their name, get a join link to share. The link's #fragment
// carries the one-time secret — it never touches the server, so share it
// over any channel you trust.
struct InviteSomeoneView: View {
    @ObservedObject var store: ThreadStore
    let onCreated: (String?) -> Void

    @State private var name = ""
    @State private var busy = false
    @State private var error: String?
    @State private var link: String?
    @State private var copied = false

    var body: some View {
        List {
            if let link {
                Section {
                    Text("Send this link to \(name.trimmingCharacters(in: .whitespaces)) — it's their one-time key into your chat. A new one can be minted later if it's lost.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(link)
                        .font(.footnote.monospaced())
                        .lineLimit(3)
                        .textSelection(.enabled)
                    ShareLink(item: URL(string: link)!) {
                        Label("Share invite link", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        UIPasteboard.general.string = link
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy link",
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } header: {
                    Text("Invite ready")
                }
            } else {
                Section {
                    TextField("Their name", text: $name)
                        .textInputAutocapitalization(.words)
                        .onSubmit(create)
                    Button {
                        create()
                    } label: {
                        if busy { ProgressView() } else { Text("Create invite") }
                    }
                    .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                } footer: {
                    Text("Creates a pending chat with them and a join link only they can use.")
                }
            }
        }
        .navigationTitle("Invite someone")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !busy else { return }
        busy = true
        error = nil
        Task {
            let r = await store.inviteSomeone(name: trimmed)
            busy = false
            if let l = r.link {
                link = l
            } else {
                error = r.error ?? "Couldn't create the invite."
            }
        }
    }
}
