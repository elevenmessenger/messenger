import LChatCore
import SwiftUI

// 🤖 The Mac's Settings window (⌘,): the native feed's theme (the web's
// palettes) and your per-server display name and profile photo — both
// encrypted under the instance key, exactly the web's publishMyLabel and
// uploadAvatar. The photo landed with #1522, alongside its iOS twin.
struct MacSettingsView: View {
    @EnvironmentObject var app: MacAppState
    @AppStorage(EmojiSkinTone.preferenceKey) private var emojiSkinTone = EmojiSkinTone.standard.rawValue
    @AppStorage("nativeTheme") private var themeName = "classic"
    @AppStorage("formatAsYouType") private var formatAsYouType = true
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
    // DM privacy (#578): who may START a direct message with you. Same
    // load/save discipline as Away — gated until /api/me answers, saved on
    // change, reverted with an inline note if the save doesn't stick.
    @State private var dmPrivacy = "everyone"
    @State private var savedDMPrivacy = "everyone"
    @State private var dmPrivacyLoaded = false
    @State private var dmPrivacyNote: String?
    @State private var hasPaidLevels = false // this space sells (or I'm subscribed to) an access level
    @State private var showMembership = false
    // Profile photo (#1522). pickedPhoto shows the chosen image straight away
    // — the roster round trip that carries the real one is behind it, and a
    // picker that looks like it did nothing reads as broken. Cleared again if
    // the save fails, so the well never shows what the space can't see.
    @State private var choosingPhoto = false
    @State private var pickedPhoto: NSImage?
    @State private var currentPhoto: NSImage?
    @State private var hasStoredPhoto = false
    @State private var savingPhoto = false
    @State private var photoNote: String?
    @State private var photoLoadID = UUID()

    private var instance: SavedInstance? {
        app.instances.first { $0.id == selectedInstanceID } ?? app.instances.first
    }

    private var api: LChatAPI? {
        guard let inst = instance, let base = inst.baseURL else { return nil }
        return LChatAPI(baseURL: base, token: inst.deviceToken)
    }

    @StateObject private var homeSignIn = MacHomeSignIn()

    var body: some View {
        Form {
            // Profile first — who you are, then your account (the sign-in
            // state + Sign Out rows), one combined section (Paul, 2026-07-15).
            Section("Profile") {
                Picker("Space", selection: $selectedInstanceID) {
                    ForEach(app.instances) { inst in
                        Text(app.instances.pickerLabel(for: inst)).tag(Optional(inst.id)) // address only for twins
                    }
                }
                .disabled(savingPhoto)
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
                // Profile photo (#1522) — the iOS twin, via a file panel
                // rather than a Photos picker: a Mac member reaches for a file.
                HStack(spacing: 12) {
                    photoWell
                        .overlay(alignment: .topTrailing) {
                            if hasPhoto {
                                AvatarRemoveButton { Task { await removePhoto() } }
                                    .disabled(savingPhoto)
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Button(hasPhoto ? "Change photo…" : "Add a photo…") { choosingPhoto = true }
                            .disabled(savingPhoto)
                        Text("Only members of this space can see it — like everything else here, it's encrypted.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if savingPhoto { ProgressView().controlSize(.small) }
                }
                if let photoNote {
                    Text(photoNote).font(.footnote).foregroundStyle(.secondary)
                }
                // Presence: pin your dot to away (activity won't flip it back).
                // Applies immediately, per server, synced across your devices.
                Toggle("Set yourself as away", isOn: $away)
                    .toggleStyle(.checkbox)
                    .disabled(!awayLoaded)
                    .onChange(of: away) { _, next in setAway(next) }
                if let awayNote {
                    Text(awayNote).font(.footnote).foregroundStyle(.secondary)
                }
                // DM privacy (#578): your DM door, per server — saved on change.
                Picker("Who can message you directly", selection: $dmPrivacy) {
                    Text("Everyone in this space").tag("everyone")
                    Text("No one").tag("nobody")
                }
                .disabled(!dmPrivacyLoaded)
                .onChange(of: dmPrivacy) { _, next in setDMPrivacy(next) }
                Text("Existing chats keep working. Admins and helper bots can always reach you.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let dmPrivacyNote {
                    Text(dmPrivacyNote).font(.footnote).foregroundStyle(.secondary)
                }
                HomeSignInSection(model: homeSignIn)
            }
            Section {
                Picker("Emoji skin tone", selection: $emojiSkinTone) {
                    ForEach(EmojiSkinTone.allCases, id: \.rawValue) { tone in
                        Text("\(tone.applying(to: "👍"))  \(tone.title)").tag(tone.rawValue)
                    }
                }
            } header: {
                Text("Emoji")
            } footer: {
                Text("Used for emoji suggestions and reactions in every space on this Mac.")
            }
            Section("Theme") {
                Picker("Appearance", selection: $app.appearance) {
                    ForEach(MacAppearance.allCases, id: \.self) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                }
                .pickerStyle(.segmented)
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
            Section {
                // Checkboxes, not switches: the grouped form style renders
                // Toggle as an iOS-style switch, but a Mac Settings window
                // conventionally uses checkboxes — and the checkbox style
                // makes the whole label clickable (Paul, 2026-07-15).
                Toggle("Convert common Markdown formatting as you type", isOn: $formatAsYouType)
                    .toggleStyle(.checkbox)
            } header: {
                Text("Composer")
            } footer: {
                // verbatim: the hint TEACHES the syntax — the markers must show.
                Text(verbatim: "e.g. **bold**, *italic* (or _italic_) and ~strikethrough~")
            }
            if hasPaidLevels {
                Section("Membership") {
                    Button("Manage membership…") { showMembership = true }
                    Text("Subscribe to a paid access level, or change and cancel your plan.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showMembership) {
            if let inst = instance {
                NavigationStack { MembershipView(store: ThreadStore(instance: inst)) }
                    .frame(minWidth: 460, minHeight: 460)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showMembership = false }
                        }
                    }
            }
        }
        // No frame here — the Settings window's single fixed size lives on the
        // TabView (LChatMacApp), so every tab shares it.
        .fileImporter(isPresented: $choosingPhoto, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            Task { await applyPhoto(url) }
        }
        .onAppear {
            selectedInstanceID = instance?.id
            name = instance?.screenName ?? ""
            loadAway()
            loadDMPrivacy()
            loadPaidLevels()
            loadPhoto()
        }
        .onChange(of: selectedInstanceID) { _, _ in
            name = instance?.screenName ?? ""
            note = nil
            photoNote = nil
            pickedPhoto = nil
            currentPhoto = nil
            hasStoredPhoto = false
            loadAway()
            loadDMPrivacy()
            loadPaidLevels()
            loadPhoto()
        }
    }

    // MARK: profile photo (#1522)

    private var hasPhoto: Bool { pickedPhoto != nil || currentPhoto != nil || hasStoredPhoto }

    @ViewBuilder private var photoWell: some View {
        ZStack {
            Circle().fill(Color(nsColor: .quaternarySystemFill))
            if let shown = pickedPhoto ?? currentPhoto {
                Image(nsImage: shown).resizable().scaledToFill()
            } else {
                Image(systemName: "person.fill").foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(Circle())
        .accessibilityLabel(hasPhoto ? "Your profile photo" : "You have no profile photo yet")
    }

    private func loadPhoto() {
        guard let inst = instance else { return }
        let loadID = UUID()
        photoLoadID = loadID
        Task {
            let store = ThreadStore(instance: inst)
            await store.refresh()
            guard photoLoadID == loadID, instance?.id == inst.id,
                  let me = store.roster.first(where: { $0.user_id == store.myUserId }) else { return }
            hasStoredPhoto = me.avatar?.isEmpty == false
            guard let source = store.avatarSource(for: me) else { return }
            let image = await BlobImageLoader.shared.image(source, maxPixel: 128)
            guard photoLoadID == loadID, instance?.id == inst.id else { return }
            currentPhoto = image
        }
    }

    private func removePhoto() async {
        guard !savingPhoto, let inst = instance else { return }
        savingPhoto = true
        photoLoadID = UUID()
        photoNote = nil
        defer { savingPhoto = false }
        let store = ThreadStore(instance: inst)
        guard await store.removeProfilePhoto() else {
            photoNote = "Couldn’t remove your photo. Try again."
            return
        }
        pickedPhoto = nil
        currentPhoto = nil
        hasStoredPhoto = false
        photoNote = "Photo removed."
    }

    private func applyPhoto(_ url: URL) async {
        guard let inst = instance else { return }
        savingPhoto = true
        photoLoadID = UUID()
        photoNote = nil
        defer { savingPhoto = false }
        // A file panel hands back a security-scoped URL; without the access
        // pair the read fails under the sandbox.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            photoNote = "Couldn't read that file — try another."
            return
        }
        let previous = pickedPhoto
        pickedPhoto = NSImage(data: data)
        let store = ThreadStore(instance: inst)
        await store.refresh()
        switch await store.setProfilePhoto(data) {
        case .published:
            photoNote = "Saved — everyone here sees it now."
        // The fresh-joiner case: the space key hasn't reached this device yet,
        // so nothing can be sealed for the space. Say so rather than claim a
        // save that didn't happen.
        case .needsKey:
            pickedPhoto = previous
            photoNote = "Still finishing your secure setup — try again in a moment."
        case .tooBig:
            pickedPhoto = previous
            photoNote = "That photo is too big — try a smaller one."
        case .failed:
            pickedPhoto = previous
            photoNote = "That didn't go through — try again."
        }
    }

    // Only surface Membership where paid access levels exist (or I'm already
    // subscribed) — no dead entry on spaces that don't sell access.
    private func loadPaidLevels() {
        hasPaidLevels = false
        Task {
            let tiers = await api?.tiers() ?? []
            hasPaidLevels = tiers.contains { $0.sellable || $0.subscribed }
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

    private func loadDMPrivacy() {
        dmPrivacyLoaded = false
        dmPrivacyNote = nil
        Task {
            if let current = await api?.dmPrivacy() {
                // The server stores "everyone" as "" — normalise for the tags.
                let v = current == "nobody" ? "nobody" : "everyone"
                savedDMPrivacy = v
                dmPrivacy = v
                dmPrivacyLoaded = true
            } else {
                dmPrivacyNote = "Couldn't load this setting."
            }
        }
    }

    private func setDMPrivacy(_ next: String) {
        guard dmPrivacyLoaded, next != savedDMPrivacy else { return } // skip programmatic sets
        dmPrivacyNote = nil
        Task {
            if await api?.setDMPrivacy(next) == true {
                savedDMPrivacy = next
            } else {
                dmPrivacy = savedDMPrivacy // didn't stick — put it back, say so inline
                dmPrivacyNote = "Couldn't save — try again."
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
            let outcome = await store.setScreenName(trimmed)
            if outcome != .failed {
                app.noteIdentity(origin: inst.origin, token: inst.deviceToken,
                                 name: trimmed, userPub: inst.userPub, userPriv: inst.userPriv)
            }
            saving = false
            switch outcome {
            case .published: note = "Saved — everyone sees “\(trimmed)” now."
            // Keyless (a fresh join whose key grant is still in flight): the
            // name is parked and publishes itself the moment the key arrives.
            case .queued: note = "Saved — “\(trimmed)” will show for everyone shortly."
            case .failed: note = "Couldn't save. Try again."
            }
        }
    }
}
