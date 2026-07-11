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
    @State private var away = false
    @State private var savedAway = false  // last server-confirmed value — makes onChange idempotent (initial load, failure revert)
    @State private var awayLoaded = false // gate the toggle until /api/me answers
    @State private var awayNote: String?
    @State private var hasPaidLevels = false // this space sells (or I'm subscribed to) an access level

    var body: some View {
        NavigationStack {
            Form {
                Section("Display name") {
                    TextField("Your name", text: $name)
                        .onSubmit { if dirty { save() } }
                    if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    Toggle("Set yourself as away", isOn: $away)
                        .disabled(!awayLoaded)
                        .onChange(of: away) { _, next in setAway(next) }
                    if let awayNote {
                        Text(awayNote).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Presence")
                } footer: {
                    Text("Your dot stays yellow until you switch this off — being active won't flip you back to online.")
                }
                if hasPaidLevels {
                    Section {
                        NavigationLink {
                            MembershipView(store: store)
                        } label: {
                            Label("Membership", systemImage: "creditcard")
                        }
                    } footer: {
                        Text("Subscribe to a paid access level, or change and cancel your plan.")
                    }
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
                // "Done" becomes "Save" the moment the name is edited — no
                // separate button to hunt for; Save writes then closes.
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        if dirty { save(thenDismiss: true) } else { dismiss() }
                    } label: {
                        if saving { ProgressView() } else { Text(dirty ? "Save" : "Done") }
                    }
                    .disabled(saving || (dirty && name.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
        }
        .onAppear { name = store.instance.screenName }
        .task {
            if let current = await store.loadAway() {
                savedAway = current
                away = current
                awayLoaded = true
            } else {
                awayNote = "Couldn't load your status."
            }
        }
        .task {
            // Only surface Membership where paid access levels exist (or the
            // member already has a subscription) — no dead entry otherwise.
            let tiers = await store.membershipTiers()
            hasPaidLevels = tiers.contains { $0.sellable || $0.subscribed }
        }
    }

    private func setAway(_ next: Bool) {
        guard awayLoaded, next != savedAway else { return } // skip programmatic sets (load, revert)
        awayNote = nil
        Task {
            if await store.setAway(next) {
                savedAway = next
            } else {
                away = savedAway // didn't stick — put the switch back, say so inline
                awayNote = "Couldn't update — try again."
            }
        }
    }

    private var dirty: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed != store.instance.screenName
    }

    private func save(thenDismiss: Bool = false) {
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
            if ok, thenDismiss { dismiss() }
        }
    }
}
