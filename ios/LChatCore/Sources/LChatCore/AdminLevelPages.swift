import SwiftUI

// 🤖 Admin's Access levels on the iPhone and Mac: the levels, a page for each,
// who's in it and what it costs, and a new one. The web's are in
// adminlevelspage.js. Donations and Contribute are set up in the apps of those
// names, which is where these two lines go.

/// These need the levels, and how the space is paid, to have been read.
private struct AdminLevelsRead<Page: View>: View {
    @ObservedObject var model: AdminModel
    @ViewBuilder let page: (AdminPay) -> Page

    var body: some View {
        Group {
            if let pay = model.levelState.pay {
                page(pay)
            } else if model.levelState.failed {
                AdminLine(AdminWords.load) { Button(AdminWords.tryAgain) { Task { await model.loadLevels() } }.buttonStyle(.borderedProminent) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await model.loadLevels() }
        .onReceive(model.$people.dropFirst()) { _ in Task { await model.loadLevels() } }
    }
}

struct AdminLevelList: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let openChat: (String) -> Void
    @StateObject private var acts = AdminActs()

    var body: some View {
        AdminLevelsRead(model: model) { pay in
            Form {
                Section { Text(AdminLevelWords.intro) }
                Section {
                    if model.levels.isEmpty { Text(AdminLevelWords.none).foregroundStyle(.quiet) }
                    ForEach(model.levels) { l in
                        AdminRow(title: l.name ?? "", sub: l.sellable ? AdminLevelWords.line(l) : "", end: (l.members ?? []).count.formatted()) { open(.level(l.id)) } lead: { EmptyView() }
                    }
                    AdminRow(title: AdminLevelWords.new) { open(.newLevel) } lead: { EmptyView() }
                }
                if pay.platform == true {
                    Section {
                        Text(pay.available == true ? AdminLevelWords.connected(as: pay.account_id ?? "")
                            : model.levelState.noStripe ? AdminLevelWords.cantConnect : AdminLevelWords.inBrowser)
                    } header: { AdminHead(AdminLevelWords.payments) }
                }
                Section {
                    AdminRow(title: AdminLevelWords.donations, sub: AdminLevelWords.donationsSub) { app("donations", AdminLevelWords.donations) } lead: { EmptyView() }
                    AdminRow(title: AdminLevelWords.contribute, sub: AdminLevelWords.contributeSub) { app("contribute", AdminLevelWords.contribute) } lead: { EmptyView() }
                } header: { AdminHead(AdminLevelWords.help) } footer: { if !acts.said.isEmpty { AdminSaid(acts.said) } }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
        }
    }

    private func app(_ id: String, _ title: String) {
        acts.act {
            guard let chat = await model.store.openOrCreateAppThread(app: id, title: title) else { return AdminWords.load }
            openChat(chat)
            return ""
        }
    }
}

/// One level's pages. When it's gone, so are they.
private struct AdminOneLevel<Page: View>: View {
    @ObservedObject var model: AdminModel
    let id: String
    let leave: () -> Void
    @ViewBuilder let page: (TierRow, AdminPay) -> Page

    var body: some View {
        AdminLevelsRead(model: model) { pay in
            if let l = model.level(id) { page(l, pay) } else { Color.clear.onAppear(perform: leave) }
        }
    }
}

struct AdminLevelPage: View {
    @ObservedObject var model: AdminModel
    let id: String
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    @StateObject private var acts = AdminActs()

    var body: some View {
        AdminOneLevel(model: model, id: id, leave: leave) { l, pay in
            Form {
                if !acts.said.isEmpty { Section { Text(acts.said) } }
                if l.key_lost == true {
                    Section { Text(AdminLevelWords.lost) }
                } else {
                    let late = model.late(l).count
                    let mine = (l.members ?? []).contains(model.store.myUserId)
                    if late > 0 || !mine {
                        Section {
                            if late > 0 { Text(AdminLevelWords.waiting(late)) }
                            if !mine { Text(AdminLevelWords.notIn) }
                        }
                    }
                    Section {
                        AdminRow(title: AdminLevelWords.members, end: (l.members ?? []).count.formatted()) { open(.levelMembers(id)) } lead: { EmptyView() }
                        Picker(AdminLevelWords.see, selection: Binding { (l.visibility ?? "").isEmpty ? "shown" : l.visibility! } set: { to in acts.act { await model.setSeen(l, by: to) } }) {
                            ForEach(AdminLevelWords.seenBy, id: \.id) { Text($0.label).tag($0.id) }
                        }
                        if pay.available == true {
                            AdminRow(title: AdminLevelWords.price, end: AdminLevelWords.line(l)) { open(.levelPrice(id)) } lead: { EmptyView() }
                        }
                    }
                }
                Section {
                    AdminButton(AdminLevelWords.delete, danger: true) { acts.ask(AdminLevelWords.askDelete(l.name ?? "", paid: l.paidFor)) { await model.deleteLevel(l) } }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
        }
    }
}

struct AdminLevelMembers<Face: View>: View {
    @ObservedObject var model: AdminModel
    let id: String
    let leave: () -> Void
    let face: (AdminPerson, CGFloat) -> Face
    @StateObject private var acts = AdminActs()
    @State private var search = ""
    /// Who was in it when the page was opened: they stay at the top.
    @State private var first: Set<String>?

    var body: some View {
        AdminOneLevel(model: model, id: id, leave: leave) { l, _ in
            let top = first ?? Set(l.members ?? [])
            let all = model.matching(search), who = all.filter { top.contains($0.id) } + all.filter { !top.contains($0.id) }
            Form {
                if !acts.said.isEmpty { Section { Text(acts.said) } }
                Section {
                    if who.isEmpty { Text(AdminWords.noMatch).foregroundStyle(.quiet) }
                    ForEach(who) { p in
                        let sub = p.me ? AdminWords.you : (l.members ?? []).contains(p.id) && !(l.have ?? []).contains(p.id) ? AdminLevelWords.noKey : ""
                        Toggle(isOn: Binding { model.isIn(p, l) } set: { press(p, l, $0) }) {
                            HStack(spacing: 12) {
                                face(p, 36).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.name)
                                    if !sub.isEmpty { Text(sub).font(.subheadline).foregroundStyle(.quiet) }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .tint(.accentColor)
                        .accessibilityLabel(sub.isEmpty ? p.name : p.name + ", " + sub) // a switch reads the picture's initial too, hidden or not
                    }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .searchable(text: $search, prompt: AdminWords.search)
            .refreshable { await model.load() }
            .onAppear { if first == nil { first = Set(l.members ?? []) } }
            .onChange(of: l.key_lost == true) { _, lost in if lost { leave() } }
        }
    }

    private func press(_ p: AdminPerson, _ l: TierRow, _ into: Bool) {
        let only = l.have ?? [] == [p.id]
        if !into, let q = AdminLevelWords.askTakeOut(p.name, only: only, paid: l.sellable || l.paid(by: p.id)) {
            return acts.ask(q) { await model.put(p, in: l, false) }
        }
        acts.said = ""
        // Not one of `acts`: several can be pressed one after another.
        Task {
            let problem = await model.put(p, in: l, into)
            if !problem.isEmpty { acts.act { problem } }
        }
    }
}

struct AdminLevelPrice: View {
    enum Field { case amount }
    @ObservedObject var model: AdminModel
    let id: String
    let leave: () -> Void
    @StateObject private var acts = AdminActs()
    @FocusState private var focus: Field?

    var body: some View {
        AdminOneLevel(model: model, id: id, leave: leave) { l, pay in
            let price = Binding { model.levelState.prices[id] ?? AdminPrice(l) } set: { model.levelState.prices[id] = $0 }
            Form {
                if !acts.said.isEmpty { Section { Text(acts.said) } }
                Section {
                    AdminField(AdminLevelWords.amount, text: price.amount, focus: $focus, as: .amount, kind: .number) { save(l) }
                    Picker(AdminLevelWords.currency, selection: price.currency) {
                        ForEach(AdminLevelWords.currencies, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    Picker(AdminLevelWords.billed, selection: price.interval) {
                        ForEach(AdminLevelWords.billedBy(l.interval ?? ""), id: \.id) { Text($0.label).tag($0.id) }
                    }
                } footer: { Text(AdminLevelWords.priceNote).foregroundStyle(.quiet) }
                if l.sellable {
                    Section { AdminButton(AdminLevelWords.stop, AdminLevelWords.stopSub) { acts.act { await model.stopSelling(l) } } }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(AdminSpaceWords.save) { save(l) }.disabled(acts.busy) }
            }
            .onAppear { if pay.available != true { leave() } }
        }
    }

    private func save(_ l: TierRow) {
        focus = nil
        if model.levelState.prices[id] == nil { model.levelState.prices[id] = AdminPrice(l) }
        acts.act {
            let said = await model.savePrice(l)
            if said == AdminLevelWords.badAmount { focus = .amount }
            return said
        }
    }
}

struct AdminNewLevelPage: View {
    enum Field { case name }
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    @StateObject private var acts = AdminActs()
    @FocusState private var focus: Field?

    var body: some View {
        Form {
            Section {
                AdminField(AdminLevelWords.name, text: Binding { model.levelState.newName } set: { model.levelState.newName = AdminAppWords.cut($0, 60) },
                           focus: $focus, as: .name, hint: AdminLevelWords.nameHint, kind: .name, done: make)
            }
            Section { AdminButton(AdminLevelWords.newYes) { make() } } footer: {
                if !acts.said.isEmpty { Text(acts.said).foregroundStyle(ReadableColor.danger) }
            }
        }
        .formStyle(.grouped)
        .adminActs(acts)
    }

    private func make() {
        acts.act {
            let made = await model.makeLevel()
            if let id = made.id {
                leave() // back from the new level is the list, not this
                open(.level(id))
            } else if made.problem == AdminLevelWords.needName { focus = .name }
            return made.problem
        }
    }
}
