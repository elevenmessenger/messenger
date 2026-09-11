import LChatCore
import SwiftUI
import UniformTypeIdentifiers

/// Your profile in the space that presented the sheet. Drafts stay local until Save.
struct SpaceProfileSheet: View {
    @ObservedObject var store: ThreadStore
    @EnvironmentObject private var app: MacAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @AppStorage("nativeTheme") private var themeName = "classic"

    @State private var name = ""
    @State private var about = ""
    @State private var away = false
    @State private var privacy = "everyone"
    @State private var savedName = ""
    @State private var savedAbout = ""
    @State private var savedAway = false
    @State private var savedPrivacy = "everyone"
    @State private var levels: [TierRow] = []
    @State private var shownLevels: [String: Bool] = [:]
    @State private var photoData: Data?
    @State private var removePhoto = false
    @State private var choosingPhoto = false
    @State private var showMembership = false
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?

    private var me: RosterEntry? { store.roster.first { $0.user_id == store.myUserId } }
    private var hasKey: Bool { store.instanceKey() != nil }
    private var canEditAbout: Bool {
        hasKey && ((me?.description_blob ?? "").isEmpty || me?.about != nil)
    }
    private var myLevels: [TierRow] {
        levels.filter { $0.mine == true || ($0.members ?? []).contains(store.myUserId) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Edit Profile").font(.title2.bold())
                Text(store.instanceName.isEmpty ? store.instance.displayName : store.instanceName)
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    photoEditor
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Screen name").font(.subheadline)
                        TextField("Screen name", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(save)
                            .onChange(of: name) { _, value in
                                if value.count > 32 { name = String(value.prefix(32)) }
                            }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("About you").font(.subheadline)
                        // The native multiline field lays out its placeholder
                        // and insertion point together, using the same insets.
                        TextField("A line or two about yourself", text: $about, axis: .vertical)
                            .textFieldStyle(.plain)
                            .lineLimit(3...3)
                            .padding(8)
                            .accessibilityLabel("About you")
                        .frame(height: 84, alignment: .topLeading)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.primary.opacity(0.15)))
                        .disabled(!canEditAbout)
                        .onChange(of: about) { _, value in
                            if value.count > 280 { about = String(value.prefix(280)) }
                        }
                        if !hasKey {
                            Text("Your photo and About you will be available when your space key finishes syncing.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !canEditAbout {
                            Text("Couldn’t read your About you text. Close and reopen this sheet to try again.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Who can message you directly", selection: $privacy) {
                            Text("Everyone in this space").tag("everyone")
                            Text("No one").tag("nobody")
                        }
                        .pickerStyle(.menu)
                        Text("Existing chats keep working. Admins and helper bots can always reach you.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !myLevels.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Your access levels").font(.subheadline)
                            ForEach(myLevels) { level in
                                Text(level.name ?? "Access level")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.tint.opacity(0.12), in: Capsule())
                                if level.visibility == "user" {
                                    Toggle("Show “\(level.name ?? "Access level")” on my profile", isOn: Binding(
                                        get: { shownLevels[level.id] ?? !(level.hidden ?? false) },
                                        set: { shownLevels[level.id] = $0 }))
                                } else if level.visibility == "hidden" {
                                    Text("“\(level.name ?? "Access level")” shows only to its members.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if levels.contains(where: { $0.sellable || $0.subscribed }) {
                        Button("Manage Membership…") { showMembership = true }
                    }
                    Toggle("Set yourself as away", isOn: $away).toggleStyle(.switch)
                }
                .disabled(!loaded || busy)
                .padding(1)
            }
            .frame(maxHeight: 520)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if !loaded && !busy { Button("Try Again") { Task { await load() } } }
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!loaded || busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 430)
        .tint(ChatTheme.named(themeName).accent.resolved(scheme))
        .interactiveDismissDisabled(busy)
        .task { await load() }
        .onChange(of: me?.about) { _, value in
            // A delayed key grant may make an existing bio readable after opening.
            if savedAbout.isEmpty && about.isEmpty, let value {
                about = value
                savedAbout = value
            }
        }
        .fileImporter(isPresented: $choosingPhoto, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                busy = true
                Task {
                    defer { busy = false }
                    let data = await Task.detached(priority: .userInitiated) { () -> Data? in
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        guard let data = try? Data(contentsOf: url) else { return nil }
                        return processImage(data, maxDim: 400)?.bytes
                    }.value
                    guard let data else { error = "Couldn’t read that image. Try another file."; return }
                    photoData = data
                    removePhoto = false
                    error = nil
                }
            case .failure:
                error = "Couldn’t open that image. Try again."
            }
        }
        .sheet(isPresented: $showMembership) {
            NavigationStack { MembershipView(store: store) }
                .frame(minWidth: 460, minHeight: 460)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showMembership = false }
                    }
                }
        }
    }

    private var hasPhoto: Bool { photoData != nil || (!removePhoto && (me?.avatar?.isEmpty == false)) }

    private var photoEditor: some View {
        VStack(spacing: 8) {
            Group {
                if let photoData, let image = NSImage(data: photoData) {
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: 72, height: 72).clipShape(Circle())
                } else {
                    NativeChatView.ThreadAvatar(title: name, source: removePhoto ? nil : me.flatMap(store.avatarSource(for:)), size: 72)
                }
            }
            .overlay(alignment: .topTrailing) {
                if hasPhoto {
                    AvatarRemoveButton {
                        photoData = nil
                        removePhoto = true
                        error = nil
                    }
                }
            }
            Button(!hasPhoto ? "Add Photo…" : "Change Photo…") {
                choosingPhoto = true
            }
            .disabled(!hasKey)
        }
        .frame(maxWidth: .infinity)
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        await store.refresh()
        async let currentAway = store.loadAway()
        async let currentPrivacy = store.loadDMPrivacy()
        async let currentLevels = store.membershipTiers()
        let (awayValue, privacyValue, levelRows) = await (currentAway, currentPrivacy, currentLevels)
        guard let me, let awayValue, let privacyValue else {
            error = "Couldn’t load your profile settings. Please try again."
            return
        }
        name = me.label.isEmpty ? store.instance.screenName : me.label
        about = me.about ?? ""
        away = awayValue
        privacy = privacyValue == "nobody" ? "nobody" : "everyone"
        savedName = name
        savedAbout = about
        savedAway = away
        savedPrivacy = privacy
        levels = levelRows
        shownLevels = Dictionary(uniqueKeysWithValues: myLevels.map { ($0.id, !($0.hidden ?? false)) })
        loaded = true
    }

    private func save() {
        let nextName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextAbout = about.trimmingCharacters(in: .whitespacesAndNewlines)
        guard loaded, !busy, !nextName.isEmpty else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            // Record each completed step: retry only the settings still unsaved.
            if removePhoto {
                guard await store.removeProfilePhoto() else {
                    error = "Couldn’t remove your photo. Try again."
                    return
                }
                removePhoto = false
            } else if let photoData {
                switch await store.setProfilePhoto(photoData, alt: me?.avatarAlt ?? "") {
                case .published: self.photoData = nil
                case .tooBig: error = "That photo is too large. Choose a smaller image."; return
                case .needsKey: error = "Your space key is still syncing. Try again in a moment."; return
                case .failed: error = "Couldn’t save your photo. Try again."; return
                }
            }
            if canEditAbout && nextAbout != savedAbout {
                guard await store.setProfileAbout(nextAbout) else {
                    error = "Couldn’t save About you. Try again."; return
                }
                savedAbout = nextAbout
            }
            if privacy != savedPrivacy {
                guard await store.setDMPrivacy(privacy) else {
                    error = "Couldn’t save who can message you. Try again."; return
                }
                savedPrivacy = privacy
            }
            if away != savedAway {
                guard await store.setAway(away) else {
                    error = "Couldn’t save your away status. Try again."; return
                }
                savedAway = away
            }
            for i in levels.indices where levels[i].visibility == "user" {
                let level = levels[i]
                guard let shown = shownLevels[level.id], shown != !(level.hidden ?? false) else { continue }
                guard await store.setProfileTierShown(level.id, shown: shown) else {
                    error = "Couldn’t save access-level visibility. Try again."; return
                }
                levels[i].hidden = !shown
            }
            if nextName != savedName {
                guard await store.setScreenName(nextName) != .failed else {
                    error = "Couldn’t save your screen name. Try again."; return
                }
                let inst = store.instance
                app.noteIdentity(origin: inst.origin, token: inst.deviceToken,
                                 name: nextName, userPub: inst.userPub, userPriv: inst.userPriv)
                savedName = nextName
            }
            await store.refresh()
            dismiss()
        }
    }
}
