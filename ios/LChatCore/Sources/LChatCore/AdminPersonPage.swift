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

    private struct Asked { let words: AdminWords.Question; let run: () async -> String }
    @State private var asked: Asked?
    @State private var asking = false
    @State private var busy = false
    @State private var said = ""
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
                if !said.isEmpty { Section { Text(said) } }
                if p.joined { joined(p) } else { invited(p) }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .buttonStyle(.plain) // rows, as on the iPhone, not a stack of buttons
            #endif
            // While something is being done the page stays as it is and its
            // buttons do nothing, so the answer is always seen.
            .allowsHitTesting(!busy)
            .alert(asked?.words.heading ?? "", isPresented: $asking, presenting: asked) { q in
                Button(q.words.yes, role: q.words.destructive ? .destructive : nil) { act(q.run) }
                Button(q.words.no, role: .cancel) {}
            } message: { q in Text(q.words.detail) }
        } else {
            // Removed here or by another admin, or the invite was cancelled.
            Color.clear.onAppear(perform: leave)
        }
    }

    @ViewBuilder private func joined(_ p: AdminPerson) -> some View {
        if !p.me {
            Section {
                button(AdminWords.message) {
                    act {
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
                if !last { button(AdminWords.stop) { ask(AdminWords.askStop) { await model.setAdmin(p, false) } } }
            } else if p.isAdmin {
                button(AdminWords.undo) { ask(AdminWords.askUndo(p.name)) { await change(p, admin: false) } }
            } else {
                button(AdminWords.make, AdminWords.makeSub) { ask(AdminWords.askMake(p.name)) { await change(p, admin: true) } }
            }
        } footer: {
            if last { Text(AdminWords.last).foregroundStyle(.quiet) }
        }
        if !p.me {
            Section {
                button(AdminWords.remove, AdminWords.removeSub, danger: true) { ask(AdminWords.askRemove(p.name)) { await model.remove(p, ban: false) } }
                button(AdminWords.ban, AdminWords.banSub, danger: true) { ask(AdminWords.askBan(p.name)) { await model.remove(p, ban: true) } }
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
                button(AdminWords.resend) {
                    act {
                        link = await model.resend(p)
                        return link == nil ? "Couldn't create the invite." : ""
                    }
                }
            }
        }
        Section {
            button(AdminWords.cancel, danger: true) { ask(AdminWords.askCancel) { await model.cancelInvite(p) } }
        }
    }

    private func button(_ title: String, _ sub: String = "", danger: Bool = false, _ run: @escaping () -> Void) -> some View {
        Button(role: danger ? .destructive : nil, action: run) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(danger ? AnyShapeStyle(ReadableColor.danger) : AnyShapeStyle(.tint))
                if !sub.isEmpty { Text(sub).font(.subheadline).foregroundStyle(.quiet) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func ask(_ words: AdminWords.Question, _ run: @escaping () async -> String) {
        asked = Asked(words: words, run: run)
        asking = true
    }

    private func change(_ p: AdminPerson, admin: Bool) async -> String {
        let problem = await model.setAdmin(p, admin)
        return problem.isEmpty ? (admin ? AdminWords.made(p.name) : AdminWords.undone(p.name)) : problem
    }

    /// Does it once, and says how it went where a screen reader hears it too.
    private func act(_ run: @escaping () async -> String) {
        guard !busy else { return }
        busy = true
        said = ""
        Task {
            said = await run()
            busy = false
            if !said.isEmpty { AccessibilityNotification.Announcement(said).post() }
        }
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
