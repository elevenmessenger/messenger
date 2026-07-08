import LChatCore
import SwiftUI

// 🤖 The Mac's Settings window (⌘,): the native feed's theme (the web's
// palettes) and your per-server display name — encrypted under the instance
// key, exactly the web's publishMyLabel. Profile photo and more later.
struct MacSettingsView: View {
    @EnvironmentObject var app: MacAppState
    @AppStorage("nativeTheme") private var themeName = "classic"
    @AppStorage(ChatTextSize.key) private var textSize = ChatTextSize.defaultSize

    @State private var name = ""
    @State private var saving = false
    @State private var note: String?
    @State private var selectedInstanceID: String?
    @FocusState private var nameFocused: Bool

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
            Section {
                // The iMessage A——A slider: seven stops over the same ladder
                // as the web slider and the View menu's ⌘+/⌘−.
                HStack(spacing: 10) {
                    Text("A").font(.system(size: 11)).foregroundStyle(.secondary)
                    Slider(value: textSizeIndex,
                           in: 0...Double(ChatTextSize.stops.count - 1), step: 1)
                    Text("A").font(.system(size: 19)).foregroundStyle(.secondary)
                }
                .accessibilityLabel("Text size")
            } header: {
                Text("Text size")
            }
            Section("Profile") {
                Picker("Server", selection: $selectedInstanceID) {
                    ForEach(app.instances) { inst in
                        Text(inst.displayName).tag(Optional(inst.id))
                    }
                }
                // No Save button: Return or leaving the field commits an edit
                // (self-gated on actual changes).
                TextField("Display name", text: $name)
                    .focused($nameFocused)
                    .onSubmit(save)
                    .onChange(of: nameFocused) { _, focused in
                        if !focused { save() }
                    }
                if saving || note != nil {
                    HStack {
                        if saving { ProgressView().controlSize(.small) }
                        if let note {
                            Text(note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        // Fixed height (not just width): the Settings window sizes per tab, and
        // after visiting the short Updates pane a height-flexible pane stays
        // shrunk instead of regrowing. The grouped Form scrolls if it ever
        // outgrows this.
        .frame(width: 420, height: 400)
        .onAppear {
            selectedInstanceID = instance?.id
            name = instance?.screenName ?? ""
        }
        .onChange(of: selectedInstanceID) { _, _ in
            name = instance?.screenName ?? ""
            note = nil
        }
    }

    // The slider moves by stop index; the pref stores the point size itself
    // (snap() forgives any stored off-ladder value).
    private var textSizeIndex: Binding<Double> {
        Binding(
            get: { Double(ChatTextSize.stops.firstIndex(of: ChatTextSize.snap(textSize)) ?? 2) },
            set: { textSize = ChatTextSize.stops[Int($0.rounded())] }
        )
    }

    private func save() {
        guard let inst = instance else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != inst.screenName, !saving else { return }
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
