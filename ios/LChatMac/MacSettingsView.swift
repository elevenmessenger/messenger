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
    @State private var away = false
    @State private var savedAway = false  // last server-confirmed value — makes onChange idempotent (load, revert)
    @State private var awayLoaded = false // gate the toggle until /api/me answers
    @State private var awayNote: String?

    private var instance: SavedInstance? {
        app.instances.first { $0.id == selectedInstanceID } ?? app.instances.first
    }

    private var api: LChatAPI? {
        guard let inst = instance, let base = inst.baseURL else { return nil }
        return LChatAPI(baseURL: base, token: inst.deviceToken)
    }

    @StateObject private var homeSignIn = MacHomeSignIn()
    @State private var confirmReset = false

    var body: some View {
        Form {
            HomeSignInSection(model: homeSignIn)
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
                // Presence: pin your dot to away (activity won't flip it back).
                // Applies immediately, per server, synced across your devices.
                Toggle("Set yourself as away", isOn: $away)
                    .disabled(!awayLoaded)
                    .onChange(of: away) { _, next in setAway(next) }
                if let awayNote {
                    Text(awayNote).font(.footnote).foregroundStyle(.secondary)
                }
            }
            #if DEBUG
            // Dev builds only: a true first-run needs the Keychain wiped —
            // identities survive reinstalls, so trashing the app isn't a reset.
            Section("Development") {
                Button("Reset app…", role: .destructive) { confirmReset = true }
                    .confirmationDialog(
                        "Erase every server, key, and message from this Mac?",
                        isPresented: $confirmReset, titleVisibility: .visible
                    ) {
                        Button("Erase Everything", role: .destructive) {
                            DevReset.wipeAll()
                            // Relaunch fresh rather than bare-terminate — a
                            // sudden quit reads as a crash. The new instance
                            // boots against the wiped stores (first-run).
                            let cfg = NSWorkspace.OpenConfiguration()
                            cfg.createsNewApplicationInstance = true
                            NSWorkspace.shared.openApplication(
                                at: Bundle.main.bundleURL, configuration: cfg
                            ) { _, _ in
                                DispatchQueue.main.async { NSApp.terminate(nil) }
                            }
                        }
                    }
            }
            #endif
        }
        .formStyle(.grouped)
        // No frame here — the Settings window's single fixed size lives on the
        // TabView (LChatMacApp), so every tab shares it.
        .onAppear {
            selectedInstanceID = instance?.id
            name = instance?.screenName ?? ""
            loadAway()
        }
        .onChange(of: selectedInstanceID) { _, _ in
            name = instance?.screenName ?? ""
            note = nil
            loadAway()
        }
    }

    private func loadAway() {
        awayLoaded = false
        awayNote = nil
        Task {
            if let current = await api?.away() {
                savedAway = current
                away = current
                awayLoaded = true
            } else {
                awayNote = "Couldn't load your status."
            }
        }
    }

    private func setAway(_ next: Bool) {
        guard awayLoaded, next != savedAway else { return } // skip programmatic sets (load, revert)
        awayNote = nil
        Task {
            if await api?.setAway(next) == true {
                savedAway = next
            } else {
                away = savedAway // didn't stick — put the switch back, say so inline
                awayNote = "Couldn't update — try again."
            }
        }
    }

    // The slider moves by stop index; the pref stores the point size itself
    // (snap() forgives any stored off-ladder value).
    private var textSizeIndex: Binding<Double> {
        Binding(
            get: { Double(ChatTextSize.stops.firstIndex(of: ChatTextSize.snap(textSize)) ?? 5) },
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
