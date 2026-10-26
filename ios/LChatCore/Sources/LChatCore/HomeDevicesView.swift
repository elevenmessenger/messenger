import SwiftUI

// 🤖 "Your devices" — the web's account-menu list (home.js § your devices),
// one copy for iOS and the Mac. Every device whose own wrap can open the
// saved list, oldest first, this one marked. Removing another device makes
// it stick (HomeSync.removeDevice): it's signed out of Eleven and needs
// approving again; removing THIS one is signing out, which the host owns
// (with its own only-way-in guard). Feedback is inline; the only modal is
// the platform's own are-you-sure, as for Sign out.

@MainActor
public final class HomeDevicesModel: ObservableObject {
    @Published public private(set) var rows: [HomeDeviceRemoval.Row] = []
    @Published public private(set) var others = 0
    @Published public private(set) var loading = false
    @Published public private(set) var busyID: String?
    /// The inline result line, and whether it's an error.
    @Published public private(set) var status: String?
    @Published public private(set) var statusIsError = false

    public init() {}

    public func load() async {
        loading = true
        defer { loading = false }
        do {
            let r = try await HomeSync.deviceRows()
            rows = r.rows
            others = r.others
        } catch {
            say("Couldn’t load your devices — check your connection and try again.", error: true)
        }
    }

    public func remove(_ row: HomeDeviceRemoval.Row) async {
        guard !row.current, busyID == nil else { return }
        busyID = row.id
        defer { busyID = nil }
        do {
            let had = try await HomeSync.removeDevice(id: row.id)
            say(had ? "\(row.label) is removed. It needs approving again to open your spaces."
                    : "That device was already gone.", error: false)
        } catch {
            say(error.localizedDescription, error: true)
        }
        await load()
    }

    private func say(_ s: String, error: Bool) {
        status = s
        statusIsError = error
    }

    /// "1 other way to unlock is set up, too." — pluralised and localised.
    nonisolated public static func othersLine(_ n: Int) -> String? {
        guard n > 0 else { return nil }
        return n == 1 ? "1 other way to unlock is set up, too."
            : "\(n.formatted()) other ways to unlock are set up, too."
    }
}

public struct HomeDevicesView: View {
    @ObservedObject var model: HomeDevicesModel
    /// "This iPhone" / "This Mac".
    let deviceNoun: String
    /// Removing this device = signing out; the host runs its own sign-out
    /// (and its only-way-in confirmation).
    let onSignOutHere: () -> Void
    @State private var confirming: HomeDeviceRemoval.Row?

    public init(model: HomeDevicesModel, deviceNoun: String = HomeDeviceKey.deviceNoun,
                onSignOutHere: @escaping () -> Void) {
        self.model = model
        self.deviceNoun = deviceNoun
        self.onSignOutHere = onSignOutHere
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Signing in proves it’s you. These devices hold the key that opens your saved spaces.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.loading && model.rows.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else if model.rows.isEmpty {
                Text("No devices keep a key to your spaces yet.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.rows) { row in
                        rowView(row)
                        if row.id != model.rows.last?.id { Divider() }
                    }
                }
            }
            if let line = HomeDevicesModel.othersLine(model.others) {
                Text(line).font(.footnote).foregroundStyle(.secondary)
            }
            if let status = model.status {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(model.statusIsError ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await model.load() }
        .confirmationDialog(confirming.map { "Remove \($0.label)?" } ?? "",
                            isPresented: Binding(get: { confirming != nil },
                                                 set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible,
                            presenting: confirming) { row in
            Button("Remove", role: .destructive) { Task { await model.remove(row) } }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text(HomeRemoval.confirmMessage())
        }
    }

    @ViewBuilder private func rowView(_ row: HomeDeviceRemoval.Row) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.label).fontWeight(.semibold)
                if let sub = subline(row) {
                    Text(sub).font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if model.busyID == row.id {
                ProgressView()
            } else if row.current {
                Button("Sign out", action: onSignOutHere)
                    .accessibilityLabel("Sign out of this \(deviceNoun)")
            } else {
                Button("Remove") { confirming = row }
                    .disabled(model.busyID != nil)
                    .accessibilityLabel("Remove \(row.label)")
            }
        }
        .padding(.vertical, 8)
    }

    private func subline(_ row: HomeDeviceRemoval.Row) -> String? {
        if row.current { return "This \(deviceNoun)" }
        guard row.added > 0 else { return nil }
        let d = Date(timeIntervalSince1970: row.added / 1000)
        return "Added " + d.formatted(date: .abbreviated, time: .omitted)
    }
}
