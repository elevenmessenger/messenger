import LChatCore
import SwiftUI

// 🤖 The Mac's Settings window (⌘,): the native feed's theme (the web's
// palettes) and your per-server display name — encrypted under the instance
// key, exactly the web's publishMyLabel. Profile photo and more later.
struct MacSettingsView: View {
    @EnvironmentObject var app: MacAppState
    @AppStorage("nativeTheme") private var themeName = "classic"

    @State private var name = ""
    @State private var saving = false
    @State private var note: String?
    @State private var selectedInstanceID: String?

    private var instance: SavedInstance? {
        app.instances.first { $0.id == selectedInstanceID } ?? app.instances.first
    }

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Chat theme", selection: $themeName) {
                    ForEach(ChatTheme.presets, id: \.id) { preset in
                        Text(preset.title).tag(preset.id)
                    }
                }
                .pickerStyle(.radioGroup)
            }
            Section("Profile") {
                Picker("Server", selection: $selectedInstanceID) {
                    ForEach(app.instances) { inst in
                        Text(inst.displayName).tag(Optional(inst.id))
                    }
                }
                TextField("Display name", text: $name)
                    .onSubmit(save)
                HStack {
                    Button("Save Name", action: save)
                        .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    if saving { ProgressView().controlSize(.small) }
                    if let note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .onAppear {
            selectedInstanceID = instance?.id
            name = instance?.screenName ?? ""
        }
        .onChange(of: selectedInstanceID) { _, _ in
            name = instance?.screenName ?? ""
            note = nil
        }
    }

    private func save() {
        guard let inst = instance else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        saving = true
        note = nil
        Task {
            let store = ThreadStore(instance: inst)
            await store.refresh()
            let ok = await store.setScreenName(trimmed)
            if ok {
                app.noteIdentity(origin: inst.origin, token: inst.deviceToken,
                                 name: trimmed, userPub: inst.userPub, userPriv: inst.userPriv)
            }
            saving = false
            note = ok ? "Saved — everyone sees “\(trimmed)” now." : "Couldn't save. Try again."
        }
    }
}
