import LChatCore
import SwiftUI
import UniformTypeIdentifiers

// 🤖 Group management (native): the members list with add-people, and group profiles.
// Key handling matches the web exactly — adding someone wraps the EXISTING
// thread key to their public key; renaming re-encrypts {name} under the
// thread key. The server never sees either in the clear.
struct MembersSheet: View {
    let store: ThreadStore
    let thread: ChatThread
    // A profile card's "Message them" — the presenter navigates; this sheet
    // just gets out of the way first.
    var onOpenThread: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var note: String?
    // A clicked member's profile card — rename them for yourself there (#577).
    @State private var profile: ProfileTarget?
    struct ProfileTarget: Identifiable { let id: String }

    private var members: [RosterEntry] {
        thread.members.compactMap { id in store.roster.first { $0.user_id == id } }
    }
    private var others: [RosterEntry] {
        // Only people who have ACCEPTED their invite: adding someone wraps the
        // thread key to their public key, so an entry without one (invite minted,
        // not yet redeemed) can't be added — the web applies the same filter.
        store.roster.filter {
            !thread.members.contains($0.user_id) && !$0.label.isEmpty && !$0.public_key.isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Members").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(members, id: \.user_id) { person in
                        row(person, selectable: false)
                    }
                    if !others.isEmpty {
                        Text("ADD PEOPLE")
                            .font(.system(size: 10, weight: .semibold)).kerning(0.5)
                            .foregroundStyle(.tertiary)
                            .padding(EdgeInsets(top: 12, leading: 8, bottom: 2, trailing: 0))
                        ForEach(others, id: \.user_id) { person in
                            row(person, selectable: true)
                        }
                    }
                }
            }
            .frame(maxHeight: 320)
            if let note {
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if !selected.isEmpty {
                // Mac-assed action placement: a compact, bold push button at the
                // sheet's bottom-right (dialog idiom), not an iOS full-width bar.
                HStack {
                    Spacer()
                    Button {
                        busy = true
                        Task {
                            let added = await store.addMembers(thread, userIDs: Array(selected))
                            busy = false
                            selected = []
                            note = added.isEmpty ? "Couldn't add anyone — try again."
                                                 : "Added \(added.count)."
                        }
                    } label: {
                        if busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(selected.count == 1 ? "Add to Group" : "Add \(selected.count) to Group")
                                .fontWeight(.semibold)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
        .tint(accent)
        .sheet(item: $profile) { target in
            MemberProfileSheet(store: store, uid: target.id,
                               onOpenThread: onOpenThread.map { open in
                                   { id in profile = nil; dismiss(); open(id) }
                               }) { e in
                NativeChatView.ThreadAvatar(title: store.displayName(for: e),
                                            source: store.avatarSource(for: e), size: 72)
            }
        }
    }

    // The user's chosen theme accent, resolved for light/dark — the hard-coded
    // classic-light purple read as a random colour in dark mode / other themes.
    @AppStorage("nativeTheme") private var themeName = "classic"
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { ChatTheme.named(themeName).accent.resolved(scheme) }

    private func row(_ person: RosterEntry, selectable: Bool) -> some View {
        Button {
            if selectable {
                if selected.contains(person.user_id) {
                    selected.remove(person.user_id)
                } else {
                    selected.insert(person.user_id)
                }
            } else if person.user_id != store.myUserId {
                // A member's row opens their profile card — where "call them
                // something else" and the rename notice live (#577).
                profile = ProfileTarget(id: person.user_id)
            }
        } label: {
            HStack(spacing: 8) {
                NativeChatView.ThreadAvatar(title: store.displayName(for: person),
                                            source: store.avatarSource(for: person), size: 26)
                Text(store.displayName(for: person)).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if person.isAgent { AgentBadge(person.isAI ? "AI" : "BOT") }
                Spacer()
                if selectable {
                    Image(systemName: selected.contains(person.user_id)
                          ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected.contains(person.user_id)
                                         ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Invite a brand-new person straight into a DM (the web's inviteSomeone):
// type their name, get the one-time join link (its #fragment carries the
// secret — never sent to the server).
struct InviteSomeoneSheet: View {
    let store: ThreadStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var busy = false
    @State private var error: String?
    @State private var link: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Invite someone").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(link == nil ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if let link {
                Text("Send this link to \(name.trimmingCharacters(in: .whitespaces)) — it's their one-time key into your chat.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Text(link)
                    .font(.system(size: 11).monospaced())
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.05)))
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy link",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                TextField("Their name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(create)
                if let error {
                    Text(error).font(.system(size: 12)).foregroundStyle(.red)
                }
                Button(action: create) {
                    if busy {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else {
                        Text("Create invite").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
        .tint(accent)
    }

    // Theme accent resolved for light/dark (see MembersSheet.accent).
    @AppStorage("nativeTheme") private var themeName = "classic"
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { ChatTheme.named(themeName).accent.resolved(scheme) }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !busy else { return }
        busy = true
        error = nil
        Task {
            let r = await store.inviteSomeone(name: trimmed)
            busy = false
            if let l = r.link { link = l } else { error = r.error ?? "Couldn't create the invite." }
        }
    }
}

struct EditGroupSheet: View {
    @ObservedObject var store: ThreadStore
    let thread: ChatThread
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var open = false
    @State private var defaultJoin = false
    @State private var savedName = ""
    @State private var savedOpen = false
    @State private var savedDefaultJoin = false
    @State private var replyTypes = GroupReplyTypes.both
    @State private var savedReplyTypes = GroupReplyTypes.both
    @State private var photoData: Data?
    @State private var removePhoto = false
    @State private var choosingPhoto = false
    @State private var busy = false
    @State private var error: String?

    private var hasPhoto: Bool { photoData != nil || (!removePhoto && (current.avatar != nil)) }

    private var current: ChatThread { store.threads.first { $0.id == thread.id } ?? thread }
    private var autoName: String {
        ThreadStore.autoGroupTitle(thread.members.filter { $0 != store.myUserId }.map { uid in
            store.roster.first { $0.user_id == uid }.map { store.displayName(for: $0) } ?? "Someone"
        })
    }
    private var canSetDefault: Bool { store.isAdmin && (current.openTier ?? "").isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit group").font(.headline)
            VStack(spacing: 8) {
                Group {
                    if let photoData, let image = NSImage(data: photoData) {
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: 72, height: 72).clipShape(Circle())
                            .accessibilityLabel("Group photo preview")
                    } else {
                        NativeChatView.ThreadAvatar(title: name.isEmpty ? autoName : name,
                                                    source: removePhoto ? nil : current.avatar, size: 72)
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
                Button(!hasPhoto ? "Add photo…" : "Change photo…") {
                    choosingPhoto = true
                }
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 5) {
                Text("Group name").font(.subheadline)
                TextField(autoName, text: $name).textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                    .onChange(of: name) { _, value in
                        if value.count > 60 { name = String(value.prefix(60)) }
                    }
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Open group", isOn: $open)
                    .disabled(!store.canEditGroupVisibility(current))
                    .onChange(of: open) { _, value in
                        if !value { defaultJoin = false }
                    }
                if let level = store.groupAccessLevelName(current) {
                    Text("Only members of \(level) can find and join. This access level is fixed once the group has opened.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Anyone in this space can find it under Discover and join.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !store.canEditGroupVisibility(current) {
                    Text("Your space key hasn’t arrived yet. Try again in a moment.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if store.isAdmin {
                Picker("Reply types", selection: $replyTypes) {
                    ForEach(GroupReplyTypes.allCases, id: \.self) { type in
                        Text(type.title).tag(type)
                    }
                }
                .pickerStyle(.menu)
            }
            if canSetDefault {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("New members join automatically", isOn: $defaultJoin)
                        .disabled(!open)
                    Text("Everyone who joins the space starts in this group. Nobody already here is added.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action: save) {
                    if busy { ProgressView().controlSize(.small) } else { Text("Save") }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(busy)
        .padding(20)
        .frame(width: 380)
        .interactiveDismissDisabled(busy)
        .onAppear {
            name = current.groupName ?? ""
            savedName = name
            open = current.visibility == "open"
            savedOpen = open
            replyTypes = current.allowedReplyTypes
            savedReplyTypes = replyTypes
            savedDefaultJoin = current.defaultJoin ?? false
            defaultJoin = open && savedDefaultJoin
        }
        .fileImporter(isPresented: $choosingPhoto, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url), NSImage(data: data) != nil else {
                    error = "Couldn’t read that image. Try another file."
                    return
                }
                photoData = data
                removePhoto = false
                error = nil
            case .failure:
                error = "Couldn’t open that image. Try again."
            }
        }
        .tint(accent)
    }

    @AppStorage("nativeTheme") private var themeName = "classic"
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { ChatTheme.named(themeName).accent.resolved(scheme) }

    private func save() {
        guard !busy else { return }
        busy = true
        error = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            // Remember each successful step so a partial failure can be retried.
            // Photo changes are staged until Save, so Cancel discards the preview.
            if removePhoto {
                guard await store.removeGroupPhoto(current) else {
                    error = "Couldn’t remove the group photo. Try again."
                    return
                }
                removePhoto = false
            } else if let photoData {
                switch await store.setGroupPhoto(current, imageData: photoData) {
                case .published: self.photoData = nil
                case .tooBig:
                    error = "That photo is too large. Choose a smaller image."
                    return
                default:
                    error = "Couldn’t save the group photo. Try again."
                    return
                }
            }
            if trimmed != savedName {
                guard await store.renameGroup(current, to: trimmed) else {
                    error = "Couldn’t save the group name. Try again."
                    return
                }
                savedName = trimmed
            }
            if open != savedOpen {
                guard await store.setGroupOpen(current, open: open) else {
                    error = "Couldn’t change whether the group is open. Try again."
                    return
                }
                savedOpen = open
            }
            if store.isAdmin && replyTypes != savedReplyTypes {
                guard await store.setGroupReplyTypes(current, replyTypes: replyTypes) else {
                    error = "Couldn’t save reply types. Your other changes were saved. Try again."
                    return
                }
                savedReplyTypes = replyTypes
            }
            // Opening must finish before enabling automatic joining.
            if canSetDefault && defaultJoin != savedDefaultJoin {
                guard await store.setGroupDefaultJoin(current, enabled: defaultJoin) else {
                    error = "Couldn’t save automatic joining. Your other changes were saved. Try again."
                    return
                }
                savedDefaultJoin = defaultJoin
            }
            dismiss()
        }
    }
}
