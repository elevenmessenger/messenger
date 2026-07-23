import SwiftUI

// 🤖 The native twin of the web's ⋮ → "Add apps" sheet (shell.js
// manageGroupApps): every group-capable app with an Add/Remove action. Adding
// or removing emits a groupapps event into the group's encrypted log — the
// button state follows the fold (the echo flips it), so what you see is what
// every member's fold agrees on. Shared by iOS and the Mac.
public struct GroupAppsSheet: View {
    @ObservedObject private var model: ChatFeedModel
    // Observed in its own right: the catalogue can learn an app while the
    // sheet is open (a member app deployed from another client — the
    // apps_changed pull), and the model only publishes when the FOLD
    // changes, not when the registry does.
    @ObservedObject private var registry: AppRegistry
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    public init(model: ChatFeedModel) {
        self.model = model
        self.registry = model.registry
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Apps")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            List {
                Section {
                    // Every group-capable app from the registry (places ∋
                    // "chat", listed) — custom and member apps included, so
                    // the sheet matches the web's, not a hand-kept subset.
                    ForEach(registry.groupApps) { app in
                        row(app)
                    }
                } footer: {
                    Text("An app added here is shared with everyone in this chat — one app, one set of data, visible to all members.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            #if os(macOS)
            .listStyle(.inset)
            #else
            .listStyle(.insetGrouped)
            #endif
        }
        #if os(macOS)
        .frame(width: 340, height: 400)
        #endif
    }

    private func row(_ app: AppManifest) -> some View {
        let added = model.groupApps.contains { $0.id == app.name }
        return HStack(spacing: 12) {
            Text(app.glyph)
                .font(.system(size: 17))
                .frame(width: 32, height: 32)
                .background(Circle().fill(.primary.opacity(0.06)))
            Text(app.title)
            Spacer()
            Button(added ? "Remove" : "Add") {
                error = nil
                if !model.sendGroupAppEvent(add: !added, app: app.id) {
                    error = "You're offline — try again in a moment."
                }
            }
            .buttonStyle(.bordered)
            .tint(added ? .secondary : .accentColor)
        }
    }
}
