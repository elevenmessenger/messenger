import SwiftUI

// 🤖 Admin's Reports on the iPhone and Mac: the list, open and closed, each
// report's own page with what can be done about it, and what admins have done.
// The web's are in adminreportspage.js.

/// The face of someone who may have gone.
@MainActor private func whoever(_ id: String, _ model: AdminModel) -> AdminPerson {
    if let p = model.person(id) { return p }
    var p = AdminPerson(id: id)
    p.name = AdminWords.formerMember
    return p
}

struct AdminReportList<Face: View>: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let face: (AdminPerson, CGFloat) -> Face
    @State private var closed = false

    var body: some View {
        let some = closed ? model.closed : model.open
        Form {
            Section {
                Picker(AdminTopic.reports.title, selection: $closed) {
                    Text(AdminReportWords.openTab(model.open.count)).tag(false)
                    Text(AdminReportWords.closed).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } footer: { Text(AdminReportWords.intro).foregroundStyle(.quiet) }
            Section {
                if some.isEmpty { Text(closed ? AdminReportWords.noneClosed : AdminReportWords.none).foregroundStyle(.quiet) }
                ForEach(some) { r in
                    AdminRow(title: model.title(r), sub: closed ? model.closedLine(r) : model.fromLine(r)) { open(.report(r.id)) } lead: { face(whoever(r.reported_id, model), 36) }
                }
            }
            Section { AdminRow(title: AdminReportWords.log) { open(.log) } lead: { EmptyView() } }
        }
        .formStyle(.grouped)
        .refreshable { await model.load() }
    }
}

struct AdminReportPage<Face: View>: View {
    @ObservedObject var model: AdminModel
    let id: String
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    let face: (AdminPerson, CGFloat) -> Face
    @StateObject private var acts = AdminActs()
    private enum Filling: String, Identifiable { case warning, level; var id: String { rawValue } }
    @State private var filling: Filling?
    @State private var level = ""

    var body: some View {
        if let r = model.report(id) {
            let who = model.name(of: r.reported_id)
            Form {
                Section {
                    HStack(spacing: 16) {
                        face(whoever(r.reported_id, model), 56).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            #if os(macOS)
                            Text(model.title(r)).font(.headline) // the title is small there
                            #endif
                            Text(model.fromLine(r)).foregroundStyle(.quiet)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                sent(r, who)
                about(r)
                if !r.isOpen {
                    Section { Text(model.closedLine(r)) }
                } else {
                    if !acts.said.isEmpty { Section { Text(acts.said) } }
                    todo(r, who)
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
            .sheet(item: $filling) { f in
                switch f {
                case .warning: warning(r, who)
                case .level: levels(r, who)
                }
            }
            .onChange(of: r.isOpen) { _, isOpen in
                if !isOpen { AccessibilityNotification.Announcement(model.closedLine(r)).post() }
            }
        } else {
            Color.clear.onAppear(perform: leave)
        }
    }

    @ViewBuilder private func sent(_ r: AdminReport, _ who: String) -> some View {
        if let c = r.content {
            if let text = c.text, !text.isEmpty {
                Section { words(Text(verbatim: text)) } header: { AdminHead(AdminReportWords.said(model.name(of: r.reporter_id))) }
            }
            if let messages = c.evidence, !messages.isEmpty {
                Section {
                    ForEach(Array(messages.enumerated()), id: \.offset) { _, m in
                        let name = m.name ?? "", text = m.text ?? ""
                        words(Text("\(Text(verbatim: (name.isEmpty ? who : name) + ":").bold()) \(Text(verbatim: text.isEmpty ? (m.attachments ?? []).joined(separator: ", ") : text))"))
                    }
                } header: { AdminHead(AdminReportWords.messages(messages.count)) }
            }
        } else {
            Section { Text(AdminReportWords.locked).foregroundStyle(.quiet) }
        }
    }

    private func words(_ text: Text) -> some View {
        text.textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func about(_ r: AdminReport) -> some View {
        if r.reported_count > 1 || r.reporter_count > 1 || !r.invited_by.isEmpty {
            Section {
                if r.reported_count > 1 { AdminRow(title: AdminWords.namedIn(r.reported_count)) { open(.topic(.reports)) } lead: { EmptyView() } }
                if r.reporter_count > 1 { Text(AdminReportWords.often(model.name(of: r.reporter_id), r.reporter_count)) }
                if !r.invited_by.isEmpty { LabeledContent(AdminReportWords.invitedBy, value: model.name(of: r.invited_by, gone: AdminWords.former)) }
            }
        }
    }

    @ViewBuilder private func todo(_ r: AdminReport, _ who: String) -> some View {
        // Someone who has gone can't be warned or removed, and nobody does
        // either to themselves here.
        let person = model.person(r.reported_id), them = person != nil && person?.me != true
        Section {
            AdminButton(AdminReportWords.close) { acts.act { await model.closeWithNothing(r) } }
            if them { AdminButton(AdminReportWords.warn(who)) { filling = .warning } }
            if them, let group = model.groupToLeave(r) {
                AdminButton(AdminReportWords.fromGroup(group.title), danger: true) {
                    acts.ask(AdminReportWords.askGroup(who, group.title)) { await model.removeFromGroup(r) }
                }
            }
            if let first = model.levelsHeld(by: r.reported_id).first {
                AdminButton(AdminReportWords.level, danger: true) {
                    level = first.id
                    filling = .level
                }
            }
            if them {
                AdminButton(AdminWords.remove, AdminWords.removeSub, danger: true) { acts.ask(AdminWords.askRemove(who, pays: model.pays(r.reported_id))) { await model.removePerson(r, ban: false) } }
                AdminButton(AdminWords.ban, AdminWords.banSub, danger: true) { acts.ask(AdminWords.askBan(who, pays: model.pays(r.reported_id))) { await model.removePerson(r, ban: true) } }
            }
        } header: { AdminHead(AdminReportWords.doing) }
    }

    private func warning(_ r: AdminReport, _ who: String) -> some View {
        let draft = Binding { model.closing.drafts[id] ?? AdminReportWords.warning } set: { model.closing.drafts[id] = $0 }
        return AdminSheet(title: AdminReportWords.warningTo(who), yes: AdminReportWords.warnSend) {
            TextField(AdminReportWords.warningTo(who), text: draft, axis: .vertical).lineLimit(4...).labelsHidden()
        } run: { await model.warn(r, draft.wrappedValue) }
    }

    private func levels(_ r: AdminReport, _ who: String) -> some View {
        AdminSheet(title: AdminReportWords.levelWhich, yes: AdminReportWords.fromLevel(who), danger: true) {
            Picker(AdminReportWords.levelWhich, selection: $level) {
                ForEach(model.levelsHeld(by: r.reported_id), id: \.id) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if model.levels.contains(where: { $0.id == level && $0.paid(by: r.reported_id) }) { Text(AdminLevelWords.stops) }
        } run: { await model.removeLevel(level, r) }
    }
}

/// Something to fill in before it's done. It stays up when it couldn't be, with
/// the line that says so, and nothing written is lost.
private struct AdminSheet<Field: View>: View {
    let title: String
    let yes: String
    var danger = false
    @ViewBuilder let field: () -> Field
    let run: () async -> String
    @StateObject private var acts = AdminActs()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    field().disabled(acts.busy)
                } header: {
                    #if os(macOS)
                    Text(title).font(.headline) // a sheet has no title there
                    #endif
                }
                if !acts.said.isEmpty { Section { Text(acts.said).foregroundStyle(ReadableColor.danger) } }
                Section {
                    AdminButton(yes, danger: danger) {
                        acts.act {
                            let problem = await run()
                            if problem.isEmpty { dismiss() }
                            return problem
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            #if os(iOS)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(acts.busy) } }
        }
        .readableColors()
        .interactiveDismissDisabled(acts.busy)
        #if os(macOS)
        .frame(width: 420, height: 320)
        #endif
    }
}

struct AdminLogPage: View {
    @ObservedObject var model: AdminModel
    private static let page = 100 // as many as the server sends at once
    @State private var entries: [AdminDeed]?
    @State private var more = false
    @State private var failed = false

    var body: some View {
        Form {
            if let entries {
                Section {
                    if entries.isEmpty { Text(AdminReportWords.logNone).foregroundStyle(.quiet) }
                    ForEach(entries) { e in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.deedLine(e))
                            Text(AdminReportWords.time(e.ts)).font(.subheadline).foregroundStyle(.quiet)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if failed { Section { Text(AdminWords.load) } }
            if entries == nil, failed { Section { AdminButton(AdminWords.tryAgain) { Task { await read() } } } }
            if more { Section { AdminButton(AdminReportWords.older) { Task { await read(back: true) } } } }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .task { await read() }
        .refreshable { await read() }
        // Read again whenever the rest of Admin is.
        .onReceive(model.$people.dropFirst()) { _ in Task { await read() } }
    }

    /// The latest, or the ones before the last it has. New ones go above what's
    /// already here, so someone reading further down keeps their place.
    private func read(back: Bool = false) async {
        let had = entries
        guard let got = await model.audit(before: back ? had?.last?.id ?? 0 : 0) else {
            if entries == nil || back { failed = true }
            return
        }
        failed = false
        let have = entries ?? []
        if back {
            entries = have + got.filter { e in !have.contains { $0.id == e.id } }
            more = got.count >= Self.page
            return
        }
        let fresh = got.filter { $0.id > have.first?.id ?? 0 }
        if have.isEmpty || fresh.count >= Self.page {
            entries = got // the first time, or so many since that some would be missing between
            more = got.count >= Self.page
        } else {
            entries = fresh + have
        }
    }
}
