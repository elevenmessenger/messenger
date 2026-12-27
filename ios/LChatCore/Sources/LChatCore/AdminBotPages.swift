import SwiftUI

// 🤖 Admin's bots on the iPhone and Mac: the ones in the space, what each is told,
// and adding one. A bot runs on a computer of the admin's (docs/bots.md); what's
// set here is what it's given when it connects. The web's is adminbotspage.js.

struct AdminBotList: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void

    var body: some View {
        AdminSpaceRead(model: model) { space in
            let able = space.settings.bots_enabled != false
            Form {
                Section {
                    if model.bots.isEmpty { Text(AdminAppWords.noBots).foregroundStyle(.quiet) }
                    ForEach(model.bots) { b in
                        AdminRow(title: AdminAppWords.name(of: b), sub: line(b)) { open(.bot(b.id)) } lead: { EmptyView() }
                    }
                }
                Section {
                    if able { AdminRow(title: AdminAppWords.addBot) { open(.newBot) } lead: { EmptyView() } } else {
                        Text(AdminAppWords.botsOff).foregroundStyle(.quiet)
                    }
                }
            }
            .formStyle(.grouped)
            .refreshable { await model.load() }
            .task { await model.loadBots() }
        }
    }

    private func line(_ b: AdminPerson) -> String {
        guard b.joined else { return AdminWords.waitingLine(b) }
        return model.apps.bots[b.id].map { $0.was.byName ? AdminAppWords.byName : AdminAppWords.mention } ?? ""
    }
}

/// What a bot is told, on its own page and when it's added.
private struct AdminBotFields: View {
    enum Field { case name, what, how, knows }
    @Binding var told: AdminBotTold
    let models: AdminModels?
    /// The model it's saved with, which may not be offered any more.
    let saved: String
    let focus: FocusState<Field?>.Binding

    var body: some View {
        Section {
            AdminField(AdminAppWords.what, text: Binding { told.what } set: { told.what = AdminAppWords.cut($0, 200) }, focus: focus, as: .what, hint: AdminAppWords.whatHint)
            AdminField(AdminAppWords.how, text: $told.how, focus: focus, as: .how, hint: AdminAppWords.howHint, lines: 3...12)
            AdminField(AdminAppWords.knows, text: $told.knows, focus: focus, as: .knows, hint: AdminAppWords.knowsHint, lines: 3...12)
        }
        Section {
            Picker(AdminAppWords.groups, selection: $told.byName) {
                Text(AdminAppWords.mention).tag(false)
                Text(AdminAppWords.byName).tag(true)
            }
            Picker(AdminAppWords.model, selection: $told.model) {
                ForEach(AdminAppWords.models(models, saved: saved), id: \.id) { Text($0.label).tag($0.id) }
            }
            Toggle(isOn: $told.listed) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(AdminAppWords.listed)
                    Text(AdminAppWords.listedSub).font(.subheadline).foregroundStyle(.quiet)
                }
            }
            .tint(.accentColor)
        }
    }
}

struct AdminBotPage: View {
    @ObservedObject var model: AdminModel
    let id: String
    let leave: () -> Void
    @StateObject private var acts = AdminActs()
    @FocusState private var focus: AdminBotFields.Field?

    var body: some View {
        if let bot = model.bot(id) { page(bot) } else {
            Color.clear.onAppear(perform: leave) // removed, here or by another admin
        }
    }

    private func page(_ bot: AdminPerson) -> some View {
        ScrollViewReader { scroll in
            Form {
                if !acts.said.isEmpty { Section { Text(acts.said) }.id("said") }
                if !bot.joined { Section { Text(AdminWords.waitingLine(bot)).foregroundStyle(.quiet) } }
                if !bot.joined, let link = model.apps.link, link.bot == id { AdminBotLink(link: link.link) }
                if let form = model.apps.bots[id] {
                    AdminBotFields(told: Binding { model.apps.bots[id]?.told ?? form.told } set: { model.apps.bots[id]?.told = $0 },
                                   models: model.space?.settings.ai_models, saved: form.was.model, focus: $focus)
                } else if model.apps.botFailed.contains(id) {
                    Section {
                        Text(AdminWords.load)
                        AdminButton(AdminWords.tryAgain) { Task { await model.loadBot(id) } }
                    }
                } else {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
                Section {
                    if !bot.joined {
                        AdminButton(AdminAppWords.newLink, AdminAppWords.newLinkSub) { acts.act { await model.newLink(for: bot) } }
                    }
                    AdminButton(AdminAppWords.removeBot, danger: true) {
                        acts.ask(AdminAppWords.askRemove(AdminAppWords.name(of: bot))) { await model.remove(bot: bot) }
                    }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .onChange(of: acts.said) { _, now in if !now.isEmpty { withAnimation { scroll.scrollTo("said") } } }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AdminSpaceWords.save) {
                        focus = nil // the line that says how it went is behind the keyboard
                        acts.act { await model.saveBot(id) }
                    }
                    .disabled(acts.busy || model.apps.bots[id] == nil)
                }
            }
        }
        .refreshable {
            await model.load()
            await model.loadBot(id)
        }
        .task {
            await model.loadSpace() // the models it can be given
            await model.loadBot(id)
        }
        .onDisappear { if model.apps.link?.bot == id { model.apps.link = nil } }
    }
}

/// A bot's link, the only time it's shown.
private struct AdminBotLink: View {
    let link: String
    @State private var copied = false

    var body: some View {
        Section {
            Text(AdminAppWords.link)
            Text(link).font(.footnote.monospaced()).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                .accessibilityHidden(true) // the one below says it
            AdminButton(AdminLinkWords.copy) {
                copyToClipboard(link)
                copied = true
                AccessibilityNotification.Announcement(AdminLinkWords.copied).post()
            }
        } footer: { if copied { AdminSaid(AdminLinkWords.copied) } }
        .onChange(of: link) { copied = false }
    }
}

struct AdminNewBotPage: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    @StateObject private var acts = AdminActs()
    @FocusState private var focus: AdminBotFields.Field?

    var body: some View {
        AdminSpaceRead(model: model) { space in
            Form {
                if space.settings.bots_enabled == false {
                    Section { Text(AdminAppWords.botsOff) }
                } else {
                    Section { Text(AdminAppWords.addIntro) }
                    Section {
                        AdminField(AdminSpaceWords.name, text: Binding { model.apps.newBot.name } set: { model.apps.newBot.name = AdminAppWords.cut($0, 60) },
                                   focus: $focus, as: .name, kind: .name)
                    }
                    AdminBotFields(told: $model.apps.newBot.told, models: space.settings.ai_models, saved: "", focus: $focus)
                    Section {
                        AdminButton(AdminAppWords.addYes) {
                            acts.act {
                                let made = await model.addBot()
                                if let id = made.id {
                                    leave() // back from the new bot is the list, not this
                                    open(.bot(id))
                                } else if made.problem == AdminAppWords.needName { focus = .name }
                                return made.problem
                            }
                        }
                    } footer: { if !acts.said.isEmpty { Text(acts.said).foregroundStyle(ReadableColor.danger) } }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
        }
    }
}
