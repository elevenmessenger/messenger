import SwiftUI

// 🤖 Admin's own pages, drawn natively: the first page (what needs you, then the
// topics), everyone in the space and one person's page, the reports and what
// admins have done, the invites and links, the name and photo, the apps and bots,
// the access levels, and the server.
// Shared by the iPhone and the Mac; each supplies its avatars and how a page is
// opened. The web's are adminoverview.js and adminpeoplepage.js.
public enum AdminPlace: Hashable {
    case home
    case topic(AdminTopic)
    case person(String)
    case report(String)
    /// The people asking to join.
    case asking
    case joinLink(String)
    case newLink
    /// What admins have done.
    case log
    /// Names and photos that won't open.
    case repair
    case bots
    case bot(String)
    case newBot
    /// The apps an admin has installed.
    case installed
    case app(String)
    case pasteApp
    case level(String)
    case levelMembers(String)
    case levelPrice(String)
    case newLevel
}

public struct AdminPages<Face: View>: View {
    @ObservedObject var model: AdminModel
    let place: AdminPlace
    /// What the first page is called.
    let home: String
    let open: (AdminPlace) -> Void
    let openChat: (String) -> Void
    /// Back out of a page there's nothing left to show on.
    let leave: () -> Void
    let face: (AdminPerson, CGFloat) -> Face
    @Environment(\.scenePhase) private var scenePhase

    public init(model: AdminModel, place: AdminPlace, home: String = "Admin", open: @escaping (AdminPlace) -> Void,
                openChat: @escaping (String) -> Void, leave: @escaping () -> Void,
                @ViewBuilder face: @escaping (AdminPerson, CGFloat) -> Face) {
        self.model = model
        self.place = place
        self.home = home
        self.open = open
        self.openChat = openChat
        self.leave = leave
        self.face = face
    }

    public var body: some View {
        Group {
            switch model.state {
            case .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .gone: AdminLine(AdminWords.gone)
            case .failed: AdminLine(AdminWords.load) { Button(AdminWords.tryAgain) { Task { await model.load() } }.buttonStyle(.borderedProminent) }
            case .ready: page
            }
        }
        .readableColors()
        .navigationTitle(title)
        .task {
            await model.load()
            await saw()
            if model.state == .ready { await AdminUpdates.shared.prepare(model.store) }
        }
        .onChange(of: scenePhase) { _, now in if now == .active { Task { await model.load() } } }
        // What Admin's chat says is waiting has been seen when it's on screen.
        .onReceive(model.store.$threads.map { $0.first(where: \.isAdminChat)?.unread == true }.removeDuplicates()) { unread in
            if unread { Task { await saw() } }
        }
        // Someone may have joined, left, or become an admin.
        .onReceive(model.store.$roster.dropFirst().removeDuplicates()) { _ in Task { await model.load() } }
    }

    private func saw() async {
        if model.state == .ready { await AdminUpdates.shared.saw(place, in: model.store) }
    }

    @ViewBuilder private var page: some View {
        switch place {
        case .home: AdminHome(model: model, open: open)
        case .topic(.people): AdminPeopleList(model: model, open: open, face: face)
        case .person(let id): AdminPersonPage(model: model, id: id, open: open, openChat: openChat, leave: leave, face: face).id(id)
        case .topic(.reports): AdminReportList(model: model, open: open, face: face)
        case .report(let id): AdminReportPage(model: model, id: id, open: open, leave: leave, face: face).id(id)
        case .log: AdminLogPage(model: model)
        case .topic(.invites): AdminInvites(model: model, open: open)
        case .asking: AdminAskingPage(model: model)
        case .joinLink(let id): AdminLinkPage(model: model, id: id, open: open, leave: leave, face: face).id(id)
        case .newLink: AdminNewLinkPage(model: model, open: open, leave: leave)
        case .topic(.profile): AdminProfilePage(model: model)
        case .topic(.server): AdminServerPage(model: model, open: open)
        case .repair: AdminRepairPage(model: model)
        case .topic(.apps): AdminAppsPage(model: model, open: open, openChat: openChat)
        case .bots: AdminBotList(model: model, open: open)
        case .bot(let id): AdminBotPage(model: model, id: id, leave: leave).id(id)
        case .newBot: AdminNewBotPage(model: model, open: open, leave: leave)
        case .installed: AdminInstalledPage(model: model, open: open)
        case .app(let name): AdminInstalledAppPage(model: model, name: name, leave: leave).id(name)
        case .pasteApp: AdminPastePage(model: model, open: open, leave: leave)
        case .topic(.levels): AdminLevelList(model: model, open: open, openChat: openChat)
        case .level(let id): AdminLevelPage(model: model, id: id, open: open, leave: leave).id(id)
        case .levelMembers(let id): AdminLevelMembers(model: model, id: id, leave: leave, face: face).id(id)
        case .levelPrice(let id): AdminLevelPrice(model: model, id: id, leave: leave).id(id)
        case .newLevel: AdminNewLevelPage(model: model, open: open, leave: leave)
        }
    }

    private var title: String {
        switch place {
        case .home: home
        case .topic(let t): t.title
        case .person(let id): model.person(id).map { $0.name.isEmpty ? AdminWords.pending : $0.name } ?? ""
        case .report(let id): model.report(id).map(model.title) ?? ""
        case .log: AdminReportWords.log
        case .asking: AdminLinkWords.asking
        case .joinLink(let id): model.link(id)?.label ?? ""
        case .newLink: AdminLinkWords.newTitle
        case .repair: AdminSpaceWords.fix
        case .bots: AdminAppWords.bots
        case .bot(let id): model.bot(id).map(AdminAppWords.name(of:)) ?? ""
        case .newBot: AdminAppWords.addTitle
        case .installed: AdminAppWords.installed
        case .app(let name): name
        case .pasteApp: AdminAppWords.pasteTitle
        case .level(let id): model.level(id)?.name ?? ""
        case .levelMembers: AdminLevelWords.members
        case .levelPrice: AdminLevelWords.price
        case .newLevel: AdminLevelWords.newTitle
        }
    }
}

/// In place of a page: one line, and what can be done about it.
struct AdminLine<Also: View>: View {
    let text: String
    let also: Also
    init(_ text: String, @ViewBuilder also: () -> Also = { EmptyView() }) { (self.text, self.also) = (text, also()) }

    var body: some View {
        VStack(spacing: 18) {
            Text(text).multilineTextAlignment(.center)
            also
        }
        .padding(24)
        .frame(maxWidth: 420, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
    }
}

/// What a group of lines is called.
struct AdminHead: View {
    let words: String
    init(_ words: String) { self.words = words }
    var body: some View { Text(words).foregroundStyle(.quiet) }
}

/// A line that goes somewhere.
struct AdminRow<Lead: View>: View {
    let title: String
    var sub = ""
    var end = ""
    var tag = ""
    var badge = 0
    let go: () -> Void
    @ViewBuilder var lead: () -> Lead
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        // Beside the title there's no room for these in the largest text.
        let under = size.isAccessibilitySize
        Button(action: go) {
            HStack(spacing: 12) {
                lead().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if !sub.isEmpty { Text(sub).font(.subheadline).foregroundStyle(.quiet) }
                    if under { extras }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if !under { extras }
                if badge > 0 {
                    // Beside a topic it's for looking at: "Needs you" above says
                    // the same thing in words.
                    Text(badge.formatted()).font(.footnote.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .foregroundStyle(.background).background(.primary, in: Capsule())
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private var extras: some View {
        if !tag.isEmpty {
            Text(tag).font(.footnote).padding(.horizontal, 10).padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
        }
        if !end.isEmpty {
            Text(end).foregroundStyle(.quiet).monospacedDigit().multilineTextAlignment(size.isAccessibilitySize ? .leading : .trailing)
        }
    }
}

private struct TopicIcon: View {
    let topic: AdminTopic
    var body: some View { Image(systemName: topic.symbol).frame(minWidth: 26).foregroundStyle(.tint) }
}

// MARK: the first page

struct AdminHome: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void

    var body: some View {
        Form {
            if model.open.isEmpty && model.asking.isEmpty {
                Section { Text(AdminWords.clear).foregroundStyle(.quiet) }
            } else {
                Section {
                    if !model.open.isEmpty {
                        AdminRow(title: AdminWords.reports(model.open.count), sub: model.reportsLine) { open(.topic(.reports)) } lead: { TopicIcon(topic: .reports) }
                    }
                    if !model.asking.isEmpty {
                        AdminRow(title: AdminWords.asking(model.asking.count), sub: model.askingLine) { open(.asking) } lead: { TopicIcon(topic: .invites) }
                    }
                } header: { AdminHead(AdminWords.needs) }
            }
            ForEach(AdminTopic.groups, id: \.topics) { group in
                Section {
                    ForEach(group.topics) { t in
                        AdminRow(title: t.title, end: count(t), badge: t == .reports ? model.open.count : t == .invites ? model.asking.count : 0) { open(.topic(t)) } lead: { TopicIcon(topic: t) }
                    }
                } header: {
                    if let title = group.title { AdminHead(title) }
                }
            }
        }
        .formStyle(.grouped)
        .refreshable { await model.load() }
    }

    private func count(_ t: AdminTopic) -> String {
        switch t {
        case .people: model.here.count.formatted()
        case .levels: model.levels.isEmpty ? "" : model.levels.count.formatted()
        default: ""
        }
    }
}

// MARK: everyone

struct AdminPeopleList<Face: View>: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let face: (AdminPerson, CGFloat) -> Face
    @State private var search = ""

    var body: some View {
        let here = model.matching(search)
        Form {
            if here.isEmpty {
                Section { Text(AdminWords.noMatch).foregroundStyle(.quiet) }
            } else {
                Section {
                    ForEach(here) { p in
                        AdminRow(title: p.name, sub: p.me ? AdminWords.you : p.namedIn > 0 ? AdminWords.namedIn(p.namedIn) : model.levels(of: p.id),
                                 tag: p.isAdmin ? AdminWords.title : "") { open(.person(p.id)) } lead: { face(p, 36) }
                    }
                }
            }
            // Nobody but whoever sent it knows the name on an invite, so a
            // search is only of people who are here.
            if search.trimmingCharacters(in: .whitespaces).isEmpty, !model.waiting.isEmpty {
                Section {
                    ForEach(model.waiting) { p in
                        AdminRow(title: p.name.isEmpty ? AdminWords.pending : p.name, sub: AdminWords.invitedAgo(p.createdAt)) { open(.person(p.id)) } lead: { face(p, 36) }
                    }
                } header: { AdminHead(AdminWords.waiting) }
            }
        }
        .formStyle(.grouped)
        .searchable(text: $search, prompt: AdminWords.search)
        .refreshable { await model.load() }
    }
}
