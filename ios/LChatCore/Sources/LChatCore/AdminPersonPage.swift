import SwiftUI

// 🤖 One person's page in Admin: what they're allowed to do, and removing them;
// or an invite nobody has used yet. Each change is asked about first, and the
// line that says how it went stays on the page.
struct AdminPersonPage<Face: View>: View {
    @ObservedObject var model: AdminModel
    let id: String
    let open: (AdminPlace) -> Void
    let openChat: (String) -> Void
    let leave: () -> Void
    let face: (AdminPerson, CGFloat) -> Face

    @StateObject private var acts = AdminActs()
    @State private var link: String?
    @State private var copied = false

    var body: some View {
        if let p = model.person(id) {
            Form {
                Section {
                    HStack(spacing: 16) {
                        face(p, 56).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            #if os(macOS)
                            Text(p.name).font(.headline) // the title is small there
                            #endif
                            let line = p.joined ? AdminWords.cameBy(p) : AdminWords.waitingLine(p)
                            if !line.isEmpty { Text(line).foregroundStyle(.quiet) }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !acts.said.isEmpty { Section { Text(acts.said) } }
                if p.joined { joined(p) } else { invited(p) }
            }
            .formStyle(.grouped)
            .adminActs(acts)
        } else {
            // Removed here or by another admin, or the invite was cancelled.
            Color.clear.onAppear(perform: leave)
        }
    }

    @ViewBuilder private func joined(_ p: AdminPerson) -> some View {
        if !p.me {
            Section {
                AdminButton(AdminWords.message) {
                    acts.act {
                        guard let chat = await model.chat(with: p) else { return model.store.loadError ?? "Couldn't start the chat. Try again." }
                        openChat(chat)
                        return ""
                    }
                }
                if p.namedIn > 0 { AdminRow(title: AdminWords.namedIn(p.namedIn)) { open(.topic(.reports)) } lead: { EmptyView() } }
            }
        }
        let last = p.me && p.isAdmin && model.admins < 2
        Section {
            AdminRow(title: AdminTopic.levels.title, end: model.levels(of: p.id)) { open(.topic(.levels)) } lead: { EmptyView() }
            if p.me {
                if !last { AdminButton(AdminWords.stop) { acts.ask(AdminWords.askStop) { await model.setAdmin(p, false) } } }
            } else if p.isAdmin {
                AdminButton(AdminWords.undo) { acts.ask(AdminWords.askUndo(p.name)) { await change(p, admin: false) } }
            } else {
                AdminButton(AdminWords.make, AdminWords.makeSub) { acts.ask(AdminWords.askMake(p.name)) { await change(p, admin: true) } }
            }
        } footer: {
            if last { Text(AdminWords.last).foregroundStyle(.quiet) }
        }
        if !p.me {
            Section {
                AdminButton(AdminWords.remove, AdminWords.removeSub, danger: true) { acts.ask(AdminWords.askRemove(p.name)) { await model.remove(p, ban: false) } }
                AdminButton(AdminWords.ban, AdminWords.banSub, danger: true) { acts.ask(AdminWords.askBan(p.name)) { await model.remove(p, ban: true) } }
            }
        }
    }

    @ViewBuilder private func invited(_ p: AdminPerson) -> some View {
        Section {
            if let link, let url = URL(string: link) {
                Text(link).font(.footnote.monospaced()).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                    .accessibilityHidden(true) // the two below say it
                ShareLink(item: url) { Label("Share invite link", systemImage: "square.and.arrow.up").foregroundStyle(.tint) }
                Button {
                    copy(link)
                    copied = true
                } label: { Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc").foregroundStyle(.tint) }
            } else if model.canResend(p) {
                AdminButton(AdminWords.resend) {
                    acts.act {
                        link = await model.resend(p)
                        return link == nil ? "Couldn't create the invite." : ""
                    }
                }
            }
        }
        Section {
            AdminButton(AdminWords.cancel, danger: true) { acts.ask(AdminWords.askCancel) { await model.cancelInvite(p) } }
        }
    }

    private func change(_ p: AdminPerson, admin: Bool) async -> String {
        let problem = await model.setAdmin(p, admin)
        return problem.isEmpty ? (admin ? AdminWords.made(p.name) : AdminWords.undone(p.name)) : problem
    }

    private func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}
