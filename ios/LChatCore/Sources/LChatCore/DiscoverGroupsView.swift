import SwiftUI

// The community directory (the web's showDiscover in shell.js): every open
// group in the space, joined or not. Join is the surface's one loud control —
// groups you're already in get the quiet variant. Shared by the iOS push
// (from New chat) and the Mac sheet so the two surfaces can't drift; the
// platform supplies navigation via onOpen.
public struct DiscoverGroupsView: View {
    @ObservedObject var store: ThreadStore
    let onOpen: (String) -> Void

    private enum Phase: Equatable {
        case loading
        case keyPending          // instance key hasn't reached this device yet
        case loaded([DiscoverGroup])
    }
    @State private var phase: Phase = .loading
    @State private var joining: String?
    @State private var failedJoin: String?

    public init(store: ThreadStore, onOpen: @escaping (String) -> Void) {
        self.store = store
        self.onOpen = onOpen
    }

    public var body: some View {
        List {
            switch phase {
            case .loading:
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowBackground(Color.clear)
            case .keyPending:
                Text("Waiting for your key to arrive — try again in a moment.")
                    .foregroundStyle(.secondary)
            case .loaded(let groups) where groups.isEmpty:
                Text("No open groups here yet. Make a group open and it shows up for everyone in this space.")
                    .foregroundStyle(.secondary)
            case .loaded(let groups):
                Section {
                    ForEach(groups) { row($0) }
                } footer: {
                    Text("Groups anyone in this space can join — no invite needed.")
                }
            }
        }
        .navigationTitle("Discover")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(_ g: DiscoverGroup) -> some View {
        HStack(spacing: 12) {
            GroupMonogram(name: g.title)
            VStack(alignment: .leading, spacing: 2) {
                Text(g.title).font(.body.weight(.medium)).lineLimit(1)
                Text(subtitle(g))
                    .font(.footnote)
                    .foregroundStyle(failedJoin == g.id ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
            Spacer(minLength: 8)
            if g.joined {
                Button("Open") { onOpen(g.id) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityLabel("Open \(g.title)")
            } else if g.locked || g.keyPending {
                // No dead Join buttons: a lock is information, not an error,
                // and the state is carried by the row text too (never a
                // glyph alone).
                Image(systemName: g.locked ? "lock" : "hourglass")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(g.locked ? "Locked" : "Waiting for your key")
            } else {
                Button { join(g) } label: {
                    if joining == g.id { ProgressView().controlSize(.small) } else { Text("Join") }
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(joining != nil)
                .accessibilityLabel("Join \(g.title)")
            }
        }
        .padding(.vertical, 2)
    }

    private func subtitle(_ g: DiscoverGroup) -> String {
        if failedJoin == g.id { return "Couldn't join — try again." }
        let count = g.memberCount == 1 ? "1 member" : "\(g.memberCount) members"
        if g.locked { return g.tierName.isEmpty ? "\(count) · limited access" : "\(count) · for \(g.tierName) only" }
        if g.keyPending { return "\(count) · your key is on its way" }
        return g.defaultJoin ? "\(count) · everyone starts here" : count
    }

    private func load() async {
        guard let groups = await store.discoverGroups() else {
            phase = .keyPending
            return
        }
        phase = .loaded(groups)
    }

    private func join(_ g: DiscoverGroup) {
        joining = g.id
        failedJoin = nil
        Task {
            let ok = await store.joinOpenGroup(g.id)
            joining = nil
            if ok {
                onOpen(g.id)
            } else {
                failedJoin = g.id
                await load() // it may have closed while the sheet was up
            }
        }
    }
}

// The same face the app draws everywhere for a photo-less name: first initial
// over a colour hashed from the name (MonogramImage's shared rules, so a
// group's Discover face matches its sidebar face once joined).
private struct GroupMonogram: View {
    let name: String
    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .red]

    var body: some View {
        ZStack {
            Circle().fill(Self.palette[MonogramImage.paletteIndex(for: name)])
            Text(MonogramImage.initial(for: name))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 38, height: 38)
        .accessibilityHidden(true)
    }
}
