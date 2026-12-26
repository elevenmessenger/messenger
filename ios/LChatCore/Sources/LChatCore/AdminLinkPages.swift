import SwiftUI

// 🤖 Admin's Invites and links on the iPhone and Mac: the first page, the people
// asking to join, a page for each join link, and making a new one. The web's are
// in adminlinkspage.js.

/// Everything here but the people asking needs the links to have been read.
private struct AdminLinksRead<Page: View>: View {
    @ObservedObject var model: AdminModel
    @ViewBuilder let page: (AdminLinks) -> Page

    var body: some View {
        Group {
            if let links = model.links {
                page(links)
            } else if model.linksFailed {
                AdminLine(AdminWords.load) { Button(AdminWords.tryAgain) { Task { await model.loadLinks() } }.buttonStyle(.borderedProminent) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await model.loadLinks() }
        // Read again whenever the rest of Admin is.
        .onReceive(model.$people.dropFirst()) { _ in Task { await model.loadLinks() } }
    }
}

private struct SeatsNote: View {
    let model: AdminModel
    var body: some View { if let note = model.seatsNote { Section { Text(note) } } }
}

struct AdminInvites: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    @StateObject private var acts = AdminActs()
    @State private var link: String?

    var body: some View {
        AdminLinksRead(model: model) { got in
            Form {
                SeatsNote(model: model)
                Section {
                    AdminRow(title: AdminLinkWords.asking, end: model.asks.isEmpty ? "" : model.asks.count.formatted()) { open(.asking) } lead: { EmptyView() }
                }
                Section {
                    ForEach(got.links) { l in
                        AdminRow(title: l.label, sub: AdminLinkWords.line(l), tag: AdminLinkWords.state(l)) { open(.joinLink(l.id)) } lead: { EmptyView() }
                    }
                    AdminRow(title: AdminLinkWords.new) { open(.newLink) } lead: { EmptyView() }
                } header: { AdminHead(AdminLinkWords.links) } footer: { Text(AdminLinkWords.linksFoot).foregroundStyle(.quiet) }
                Section {
                    Toggle(AdminLinkWords.members, isOn: Binding { got.members } set: { on in acts.act { await model.setMembersInvite(on) } })
                        .tint(.accentColor)
                    if let link { AdminLinkRows(link: link) } else {
                        AdminButton(AdminLinkWords.admin, AdminLinkWords.adminSub) {
                            acts.act {
                                link = await model.inviteAdmin()
                                return link == nil ? "Couldn't create the invite." : ""
                            }
                        }
                    }
                } footer: { if !acts.said.isEmpty { Text(acts.said).foregroundStyle(.primary) } }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
        }
    }
}

struct AdminAskingPage: View {
    @ObservedObject var model: AdminModel
    @StateObject private var acts = AdminActs()
    @AccessibilityFocusState private var on: String?

    var body: some View {
        Form {
            SeatsNote(model: model)
            if !acts.said.isEmpty { Section { Text(acts.said) } }
            if model.asks.isEmpty { Section { Text(AdminLinkWords.noOne).foregroundStyle(.quiet).accessibilityFocused($on, equals: "") } }
            ForEach(model.asks) { q in
                let about = q.locked ? AdminLinkWords.locked : q.note
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: q.who).font(.headline)
                        if !about.isEmpty { Text(verbatim: about).textSelection(.enabled) }
                        Text(AdminLinkWords.asked(q)).font(.subheadline).foregroundStyle(.quiet)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    // Said here: text that can be selected is left out of a
                    // row that's read as one.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel([q.who, about, AdminLinkWords.asked(q)].filter { !$0.isEmpty }.joined(separator: ", "))
                    .accessibilityFocused($on, equals: q.id)
                    AdminButton(AdminLinkWords.letIn) { decide(q, letIn: true) }.accessibilityLabel(AdminLinkWords.letIn(q.who))
                    AdminButton(AdminLinkWords.decline) { decide(q, letIn: false) }.accessibilityLabel(AdminLinkWords.decline(q.who))
                }
            }
        }
        .formStyle(.grouped)
        .adminActs(acts)
        .refreshable { await model.load() }
        .task { await model.loadLinks() } // for the paid seats
    }

    private func decide(_ q: AdminAsk, letIn: Bool) {
        let next = model.asks.firstIndex(of: q).flatMap { i in model.asks.dropFirst(i + 1).first ?? model.asks.first { $0 != q } }
        acts.act {
            let problem = await model.decide(q, letIn: letIn)
            if problem.isEmpty { on = next?.id ?? "" } // what was pressed has gone
            return problem
        }
    }
}

struct AdminLinkPage<Face: View>: View {
    @ObservedObject var model: AdminModel
    let id: String
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    let face: (AdminPerson, CGFloat) -> Face
    @StateObject private var acts = AdminActs()

    var body: some View {
        AdminLinksRead(model: model) { got in
            if let l = model.link(id) { page(l, got) } else {
                Color.clear.onAppear(perform: leave) // deleted, here or by another admin
            }
        }
    }

    private func page(_ l: AdminJoinLink, _ got: AdminLinks) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    #if os(macOS)
                    Text(l.label).font(.headline) // the title is small there
                    #endif
                    Text(AdminLinkWords.about(l)).foregroundStyle(.quiet)
                }
            }
            if !acts.said.isEmpty { Section { Text(acts.said) } }
            Section {
                AdminButton(AdminLinkWords.copy) {
                    copyToClipboard(model.url(of: l))
                    acts.act { AdminLinkWords.copied }
                }
                // Only the address: the link's name is for admins.
                if let url = URL(string: model.url(of: l)) { ShareLink(item: url) { Text(AdminLinkWords.share).foregroundStyle(.tint) } }
            }
            Section {
                if l.isOpen || got.canBeOpen {
                    Picker(AdminLinkWords.who, selection: Binding { l.isOpen } set: { open in
                        if open { acts.ask(AdminLinkWords.askOpen(model.firstGroups)) { await model.change(l, .open(true)) } }
                        else { acts.act { await model.change(l, .open(false)) } }
                    }) {
                        Text(AdminLinkWords.askFirst).tag(false)
                        Text(AdminLinkWords.anyone).tag(true)
                    }
                } else {
                    LabeledContent(AdminLinkWords.who) { Text(AdminLinkWords.askFirst).foregroundStyle(.quiet) }
                }
                AdminLimits(many: Binding { l.max_joins } set: { n in acts.act { await model.change(l, .many(n)) } },
                            stops: Binding { l.expires_at } set: { ts in acts.act { await model.change(l, .stops(ts)) } })
            } footer: {
                if !l.isOpen && !got.canBeOpen { Text(AdminLinkWords.noBot).foregroundStyle(.quiet) }
            }
            let lately = model.cameIn(by: l)
            if !lately.isEmpty {
                Section {
                    ForEach(lately) { p in
                        AdminRow(title: p.name, sub: AdminLinkWords.joined(p)) { open(.person(p.id)) } lead: { face(p, 36) }
                    }
                } header: { AdminHead(AdminLinkWords.lately) }
            }
            Section {
                AdminButton(l.paused ? AdminLinkWords.resume : AdminLinkWords.pause) { acts.act { await model.change(l, .paused(!l.paused)) } }
                AdminButton(AdminLinkWords.address, AdminLinkWords.addressSub) { acts.ask(AdminLinkWords.askAddress(l.label)) { await model.newAddress(l) } }
                AdminButton(AdminLinkWords.delete, danger: true) { acts.ask(AdminLinkWords.askDelete(l.label)) { await model.delete(l) } }
            }
        }
        .formStyle(.grouped)
        .adminActs(acts)
        .refreshable { await model.load() }
    }
}

/// How many people, and until when.
private struct AdminLimits: View {
    @Binding var many: Int
    @Binding var stops: Int

    var body: some View {
        Picker(AdminLinkWords.many, selection: $many) {
            ForEach(AdminLinkWords.manyChoices(many), id: \.self) { Text(AdminLinkWords.upTo($0)).tag($0) }
        }
        Picker(AdminLinkWords.stops, selection: $stops) {
            ForEach(AdminLinkWords.stopsChoices(stops), id: \.self) { Text(AdminLinkWords.until($0)).tag($0) }
        }
    }
}

struct AdminNewLinkPage: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    @StateObject private var acts = AdminActs()
    @FocusState private var naming: Bool

    var body: some View {
        AdminLinksRead(model: model) { got in
            let isOpen = model.newLink.isOpen && got.canBeOpen
            Form {
                Section {
                    TextField(AdminLinkWords.name, text: Binding { model.newLink.name } set: { model.newLink.name = AdminModel.cut($0) }, prompt: Text(AdminLinkWords.nameHint))
                        .labelsHidden()
                        .focused($naming)
                        .onChange(of: model.newLink.name) { acts.said = "" } // it has one now
                } header: { AdminHead(AdminLinkWords.name) }
                Section {
                    choice(AdminLinkWords.askFirst, AdminLinkWords.askFirstSub, chosen: !isOpen) { model.newLink.isOpen = false }
                    choice(AdminLinkWords.anyone, got.canBeOpen ? AdminLinkWords.anyoneSub : AdminLinkWords.noBotNew, chosen: isOpen, able: got.canBeOpen) { model.newLink.isOpen = true }
                } header: { AdminHead(AdminLinkWords.who) } footer: {
                    if isOpen {
                        Text(AdminLinkWords.open(model.firstGroups) + (got.seats.map { " " + AdminLinkWords.seatsLeft($0.paid) } ?? "")).foregroundStyle(.quiet)
                    }
                }
                Section { AdminLimits(many: $model.newLink.many, stops: $model.newLink.stops) }
                Section {
                    AdminButton(AdminLinkWords.create) {
                        acts.act {
                            let made = await model.makeLink()
                            if let id = made.id {
                                leave() // back from the new link is the list, not this
                                open(.joinLink(id))
                            } else if made.problem == AdminLinkWords.needName { naming = true }
                            return made.problem
                        }
                    }
                } footer: { if !acts.said.isEmpty { Text(acts.said).foregroundStyle(ReadableColor.danger) } }
            }
            .formStyle(.grouped)
            .adminActs(acts)
        }
    }

    @ViewBuilder private func choice(_ title: String, _ sub: String, chosen: Bool, able: Bool = true, _ pick: @escaping () -> Void) -> some View {
        let words = VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(able ? AnyShapeStyle(.primary) : AnyShapeStyle(.quiet))
            Text(sub).font(.subheadline).foregroundStyle(.quiet)
        }
        .fixedSize(horizontal: false, vertical: true)
        if able {
            Button(action: pick) {
                HStack(spacing: 12) {
                    words
                    Spacer(minLength: 8)
                    Image(systemName: "checkmark").foregroundStyle(.tint).opacity(chosen ? 1 : 0).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        } else {
            // Not a dimmed button: why it can't be chosen has to be readable.
            words.accessibilityElement(children: .combine)
        }
    }
}

/// An invite link that has just been made, to share or copy.
struct AdminLinkRows: View {
    let link: String
    @State private var copied = false

    var body: some View {
        if let url = URL(string: link) {
            Text(link).font(.footnote.monospaced()).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                .accessibilityHidden(true) // the two below say it
            ShareLink(item: url) { Label("Share invite link", systemImage: "square.and.arrow.up").foregroundStyle(.tint) }
            Button {
                copyToClipboard(link)
                copied = true
            } label: { Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc").foregroundStyle(.tint) }
        }
    }
}

@MainActor private func copyToClipboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}
