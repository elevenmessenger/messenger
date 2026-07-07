import LChatCore
import SwiftUI

// 🤖 Per-server settings (the cog beside search): display name — encrypted
// under the instance key, exactly the web's publishMyLabel — and the native
// feed's theme (the web's palettes, transcribed in ChatTheme). A proper
// profile panel (photo etc.) comes later.
struct ServerSettingsSheet: View {
    let store: ThreadStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("nativeTheme") private var themeName = "classic"

    @State private var name = ""
    @State private var saving = false
    @State private var note: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Display name") {
                    TextField("Your name", text: $name)
                    Button {
                        save()
                    } label: {
                        if saving { ProgressView() } else { Text("Save name") }
                    }
                    .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                Section("Theme") {
                    Picker("Theme", selection: $themeName) {
                        ForEach(ChatTheme.presets, id: \.id) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    Text("Notifications are managed in Settings ▸ Notifications ▸ Eleven.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(store.instance.hostLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { name = store.instance.screenName }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        saving = true
        Task {
            let ok = await store.setScreenName(trimmed)
            if ok {
                // Outgoing payloads carry the SavedInstance's name — persist it.
                var instances = InstancesStore.load()
                if let i = instances.firstIndex(where: { $0.id == store.instance.id }) {
                    instances[i].screenName = trimmed
                    InstancesStore.save(instances)
                }
            }
            saving = false
            note = ok ? "Saved — everyone sees “\(trimmed)” now."
                      : "Couldn't save. Try again."
        }
    }
}
