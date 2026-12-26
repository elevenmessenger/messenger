import SwiftUI
import UniformTypeIdentifiers

// 🤖 Admin's Apps and bots on the iPhone and Mac: what members can use and make,
// and the installed apps. The bots are in AdminBotPages.swift. The web's is
// adminappspage.js.

struct AdminAppsPage: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let openChat: (String) -> Void
    @StateObject private var acts = AdminActs()
    /// Which group what was said is about.
    @State private var group = ""

    var body: some View {
        AdminSpaceRead(model: model) { space in
            let s = space.settings
            Form {
                Section { Text(AdminAppWords.intro) }
                Section {
                    toggle(AdminAppWords.ai, s.ai_enabled != false, "ai_enabled") { $0.ai_enabled = $1 }
                    toggle(AdminAppWords.apps, s.apps_enabled != false, "apps_enabled") { $0.apps_enabled = $1 }
                    Picker(AdminAppWords.who, selection: Binding { s.space_installs_admins == true } set: { only in
                        set("space_installs_admins", only) { $0.space_installs_admins = $1 }
                    }) {
                        Text(AdminAppWords.anyone).tag(false)
                        Text(AdminAppWords.admins).tag(true)
                    }
                } header: { AdminHead(AdminAppWords.everyone) } footer: {
                    foot(["ai_enabled", "apps_enabled", "space_installs_admins"], also: s.ai_enabled == false ? AdminAppWords.aiOff : "")
                }
                Section {
                    toggle(AdminAppWords.bots, s.bots_enabled != false, "bots_enabled") { $0.bots_enabled = $1 }
                    toggle(AdminAppWords.own, s.member_apps_enabled != false, "member_apps_enabled") { $0.member_apps_enabled = $1 }
                } header: { AdminHead(AdminAppWords.make) } footer: { foot(["bots_enabled", "member_apps_enabled"]) }
                Section {
                    AdminRow(title: AdminAppWords.bots, end: count(model.bots.count)) { open(.bots) } lead: { EmptyView() }
                    AdminRow(title: AdminAppWords.installed, end: count(model.apps.installed?.count ?? 0)) { open(.installed) } lead: { EmptyView() }
                    AdminRow(title: AdminAppWords.hooks) {
                        group = "hooks"
                        acts.act {
                            guard let chat = await model.store.openOrCreateAppThread(app: "webhooks", title: AdminAppWords.hooks) else { return AdminWords.load }
                            openChat(chat)
                            return ""
                        }
                    } lead: { EmptyView() }
                } header: { AdminHead(AdminAppWords.setUp) } footer: { foot(["hooks"]) }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
            .task { await model.loadInstalled() }
        }
    }

    private func count(_ n: Int) -> String { n == 0 ? "" : n.formatted() }

    private func set(_ key: String, _ on: Bool, _ change: @escaping (inout AdminSpace.Settings, Bool) -> Void) {
        group = key
        acts.act { await model.setFeature([key: on]) { change(&$0, on) } }
    }
    private func toggle(_ title: String, _ now: Bool, _ key: String, _ change: @escaping (inout AdminSpace.Settings, Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding { now } set: { set(key, $0, change) }).tint(.accentColor)
    }
    @ViewBuilder private func foot(_ mine: [String], also: String = "") -> some View {
        let said = mine.contains(group) ? acts.said : ""
        if !said.isEmpty || !also.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !said.isEmpty { AdminSaid(said) }
                if !also.isEmpty { Text(also).foregroundStyle(.quiet) }
            }
        }
    }
}

// MARK: installed apps

/// These need the list of what's installed to have been read.
private struct AdminInstalledRead<Page: View>: View {
    @ObservedObject var model: AdminModel
    @ViewBuilder let page: ([AdminInstalledApp]) -> Page

    var body: some View {
        Group {
            if let all = model.apps.installed {
                page(all)
            } else if model.apps.failed {
                AdminLine(AdminWords.load) { Button(AdminWords.tryAgain) { Task { await model.loadInstalled() } }.buttonStyle(.borderedProminent) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await model.loadInstalled() }
        .onReceive(model.$people.dropFirst()) { _ in Task { await model.loadInstalled() } }
    }
}

struct AdminInstalledPage: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    @StateObject private var acts = AdminActs()
    @State private var choosing = false

    var body: some View {
        AdminInstalledRead(model: model) { all in
            Form {
                Section { Text(AdminAppWords.warning) }
                Section {
                    if all.isEmpty { Text(AdminAppWords.noApps).foregroundStyle(.quiet) }
                    ForEach(all) { a in
                        AdminRow(title: a.name, sub: AdminAppWords.line(a)) { open(.app(a.name)) } lead: { EmptyView() }
                    }
                }
                Section {
                    AdminButton(AdminAppWords.fromFile) { choosing = true }
                    AdminRow(title: AdminAppWords.paste) { open(.pasteApp) } lead: { EmptyView() }
                } footer: { if !acts.said.isEmpty { AdminSaid(acts.said) } }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.javaScript]) { result in
                guard case .success(let url) = result else { return }
                let allowed = url.startAccessingSecurityScopedResource()
                let source = try? String(contentsOf: url, encoding: .utf8)
                if allowed { url.stopAccessingSecurityScopedResource() }
                acts.act {
                    guard let source else { return AdminAppWords.unreadable }
                    let name = AdminAppWords.name(from: url.lastPathComponent)
                    let problem = await model.install(name, source)
                    if problem.isEmpty { open(.app(name)) }
                    return problem
                }
            }
        }
    }
}

struct AdminPastePage: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    let leave: () -> Void
    @StateObject private var acts = AdminActs()
    @FocusState private var focus: String?

    var body: some View {
        Form {
            Section { Text(AdminAppWords.warning) }
            Section {
                AdminField(AdminAppWords.pasteName, text: $model.apps.pasteName, focus: $focus, as: "name", kind: .code)
                AdminField(AdminAppWords.pasteCode, text: $model.apps.pasteCode, focus: $focus, as: "code", kind: .code, lines: 8...20)
            }
            Section {
                AdminButton(AdminAppWords.install) {
                    let name = model.apps.pasteName.trimmingCharacters(in: .whitespacesAndNewlines)
                    acts.act {
                        let problem = await model.install(name, model.apps.pasteCode)
                        if problem.isEmpty {
                            (model.apps.pasteName, model.apps.pasteCode) = ("", "")
                            leave() // back from the app is the list, not this
                            open(.app(name))
                        } else {
                            focus = problem == AdminAppWords.badName ? "name" : problem == AdminAppWords.noCode ? "code" : nil
                        }
                        return problem
                    }
                }
            } footer: { if !acts.said.isEmpty { Text(acts.said).foregroundStyle(ReadableColor.danger) } }
        }
        .formStyle(.grouped)
        .adminActs(acts)
    }
}

struct AdminInstalledAppPage: View {
    @ObservedObject var model: AdminModel
    let name: String
    let leave: () -> Void
    @StateObject private var acts = AdminActs()

    var body: some View {
        AdminInstalledRead(model: model) { all in
            if let a = all.first(where: { $0.name == name }) {
                Form {
                    if !acts.said.isEmpty { Section { Text(acts.said) } }
                    Section { Text(AdminAppWords.line(a) + (a.on_disk == true ? ". " + AdminAppWords.onServer : ".")).foregroundStyle(.quiet) }
                    Section {
                        if let url = model.source(of: a) { Link(destination: url) { Text(AdminAppWords.source).foregroundStyle(.tint) } }
                        if a.on_disk != true {
                            AdminButton(AdminAppWords.delete, danger: true) { acts.ask(AdminAppWords.askDelete(name)) { await model.delete(a) } }
                        }
                    }
                }
                .formStyle(.grouped)
                .adminActs(acts)
                .refreshable { await model.load() }
                .onAppear {
                    guard model.apps.fresh == name else { return }
                    model.apps.fresh = ""
                    acts.act { AdminAppWords.installed(name) }
                }
            } else {
                Color.clear.onAppear(perform: leave) // deleted, here or by another admin
            }
        }
    }
}
