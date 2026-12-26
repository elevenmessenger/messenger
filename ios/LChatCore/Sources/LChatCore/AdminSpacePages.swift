import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// 🤖 Admin's Name and photo, and Server, on the iPhone and Mac. The web's are
// adminprofilepage.js and adminserverpage.js.

/// Both need the space's settings to have been read.
private struct AdminSpaceRead<Page: View>: View {
    @ObservedObject var model: AdminModel
    @ViewBuilder let page: (AdminSpace) -> Page

    var body: some View {
        Group {
            if let space = model.space {
                page(space)
            } else if model.spaceFailed {
                AdminLine(AdminWords.load) { Button(AdminWords.tryAgain) { Task { await model.loadSpace() } }.buttonStyle(.borderedProminent) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await model.loadSpace() }
        // Read again whenever the rest of Admin is.
        .onReceive(model.$people.dropFirst()) { _ in Task { await model.loadSpace() } }
    }
}

// MARK: name and photo

struct AdminProfilePage: View {
    @ObservedObject var model: AdminModel
    @StateObject private var acts = AdminActs()
    /// Whether what was said is about sealing it, which is at the other end.
    @State private var aboutSeal = false
    @State private var describing: String?
    @FocusState private var focus: SpaceBranding.Word?

    var body: some View {
        AdminSpaceRead(model: model) { space in
            ScrollViewReader { page in
                Form {
                    if !acts.said.isEmpty && !aboutSeal { Section { Text(acts.said) }.id("said") }
                    Section { photo(space) }
                    Section {
                        field(AdminSpaceWords.name, .name)
                        field(AdminSpaceWords.description, .description, hint: AdminSpaceWords.descriptionHint)
                    }
                    Section {
                        field(AdminSpaceWords.name, .admin_name)
                        field(AdminSpaceWords.email, .admin_email)
                    } header: { AdminHead(AdminSpaceWords.contact) } footer: { Text(AdminSpaceWords.contactFoot).foregroundStyle(.quiet) }
                    Section { AdminInvitation(model: model, alt: space.words[.avatar_alt] ?? "") }
                    Section {
                        Toggle(AdminSpaceWords.seal, isOn: Binding { space.sealed } set: { on in act(aboutSeal: true) { await model.setSealed(on) } })
                            .tint(.accentColor)
                    } header: { AdminHead(AdminSpaceWords.privacy) } footer: {
                        VStack(alignment: .leading, spacing: 8) {
                            if !acts.said.isEmpty && aboutSeal { AdminSaid(acts.said) }
                            Text(AdminSpaceWords.sealFoot + (space.hosted ? " " + AdminSpaceWords.sealHosted : "")).foregroundStyle(.quiet)
                        }
                    }
                }
                .formStyle(.grouped)
                .adminActs(acts)
                .refreshable { await model.load() }
                .onChange(of: acts.said) { _, now in
                    if !now.isEmpty && !aboutSeal { withAnimation { page.scrollTo("said") } }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button(AdminSpaceWords.save, action: save).disabled(acts.busy) }
                }
            }
        }
    }

    private func act(aboutSeal: Bool = false, _ run: @escaping () async -> String) {
        guard !acts.busy else { return }
        self.aboutSeal = aboutSeal
        acts.act(run)
    }

    private func save() {
        focus = nil // the line that says how it went is behind the keyboard
        act { await model.saveSpace() }
    }

    // The label is always there, not only until something is written.
    private func field(_ label: String, _ word: SpaceBranding.Word, hint: String = "") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.quiet).accessibilityHidden(true)
            let text = Binding { model.draft[word] } set: { model.draft[word] = $0 }
            Group {
                if word == .description {
                    TextField(label, text: text, prompt: Text(hint).foregroundStyle(.quiet), axis: .vertical).lineLimit(3...12)
                } else {
                    TextField(label, text: text, prompt: Text(verbatim: "")).onSubmit(save)
                }
            }
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .focused($focus, equals: word)
            #if os(iOS)
            .accessibilityLabel(label) // the Mac reads the field's own
            .keyboardType(word == .admin_email ? .emailAddress : .default)
            .textInputAutocapitalization(word == .admin_email ? .never : word == .description ? .sentences : .words)
            .submitLabel(.done)
            #endif
            .autocorrectionDisabled(word == .admin_email)
        }
        .contentShape(Rectangle())
        .onTapGesture { focus = word }
    }

    // MARK: the photo

    @ViewBuilder private func photo(_ space: AdminSpace) -> some View {
        HStack(spacing: 16) {
            AdminSpacePhoto(photo: model.photo, alt: space.words[.avatar_alt] ?? "", size: 64)
            AdminPhotoButton(title: space.hasPhoto ? AdminSpaceWords.change : AdminSpaceWords.upload) { picture in
                act { await model.savePhoto(picture) }
            }
            Spacer(minLength: 0)
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        if space.hasPhoto {
            if describing != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AdminSpaceWords.describeBox).font(.subheadline).foregroundStyle(.quiet).accessibilityHidden(true)
                    // A field that's going away says what was in it once more.
                    TextField(AdminSpaceWords.describeBox, text: Binding { describing ?? "" } set: { if describing != nil { describing = AdminSpaceDraft.cut($0, .avatar_alt) } }, prompt: Text(verbatim: ""))
                        .labelsHidden().multilineTextAlignment(.leading)
                        #if os(iOS)
                        .accessibilityLabel(AdminSpaceWords.describeBox)
                        #endif
                        .focused($focus, equals: .avatar_alt)
                        .onSubmit(describe)
                        .onAppear { focus = .avatar_alt } // once it's there to be written in
                }
                AdminButton(AdminSpaceWords.save) { describe() }
                AdminButton(AdminSpaceWords.cancel) { describing = nil }
            } else {
                AdminButton(AdminSpaceWords.describe) {
                    describing = space.words[.avatar_alt] ?? ""
                }
            }
            AdminButton(AdminSpaceWords.removePhoto, danger: true) {
                act {
                    let said = await model.removePhoto()
                    if model.space?.hasPhoto == false { describing = nil }
                    return said
                }
            }
        }
    }

    private func describe() {
        act {
            // Return can be heard before the last letter is, so what was
            // written is read here and not when it was pressed.
            guard let alt = describing else { return "" }
            let said = await model.describePhoto(alt)
            if said == AdminSpaceWords.saved { describing = nil }
            return said
        }
    }
}

/// The space's photo, or the speech bubble an invitation has without one.
private struct AdminSpacePhoto: View {
    let photo: AdminPhoto
    let alt: String
    let size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size / 4, style: .continuous)
        Group {
            if let image {
                image.resizable().scaledToFill().accessibilityLabel(alt).accessibilityHidden(alt.isEmpty)
            } else {
                Text(verbatim: "💬").font(.system(size: size * 0.47)).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary).accessibilityHidden(true)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
    }

    private var image: Image? {
        guard case .there(let bytes) = photo else { return nil }
        #if os(macOS)
        return NSImage(data: bytes).map(Image.init(nsImage:))
        #else
        return UIImage(data: bytes).map(Image.init(uiImage:))
        #endif
    }
}

/// Chooses a picture: from Photos on the iPhone, a file on the Mac. `chosen` gets
/// nil when what was chosen couldn't be read.
private struct AdminPhotoButton: View {
    let title: String
    let chosen: (Data?) -> Void
    #if os(macOS)
    @State private var choosing = false
    var body: some View {
        Button { choosing = true } label: { Text(title).foregroundStyle(.tint).contentShape(Rectangle()) }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                let allowed = url.startAccessingSecurityScopedResource()
                defer { if allowed { url.stopAccessingSecurityScopedResource() } }
                chosen(try? Data(contentsOf: url))
            }
    }
    #else
    @State private var item: PhotosPickerItem?
    var body: some View {
        PhotosPicker(selection: $item, matching: .images, photoLibrary: .shared()) { Text(title).foregroundStyle(.tint).frame(minHeight: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .onChange(of: item) { _, now in
                guard let now else { return }
                item = nil // so the same one can be chosen again
                Task { chosen(try? await now.loadTransferable(type: Data.self)) }
            }
    }
    #endif
}

/// What people see when they're invited, as it's being written (web/pages/join.html).
private struct AdminInvitation: View {
    @ObservedObject var model: AdminModel
    let alt: String
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            let name = model.draft[.name].trimmingCharacters(in: .whitespacesAndNewlines)
            let about = model.draft[.description].trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(spacing: 8) {
                AdminSpacePhoto(photo: model.photo, alt: alt, size: 72)
                Text(AdminSpaceWords.invited(name)).font(.headline)
                Text(AdminSpaceWords.chat).font(.subheadline).foregroundStyle(.quiet)
                if !about.isEmpty { Text(verbatim: about) }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(AdminSpaceWords.see)
                Text(AdminSpaceWords.seeSub).font(.subheadline).foregroundStyle(.quiet)
            }
            .fixedSize(horizontal: false, vertical: true)
            #if os(macOS)
            // The whole line, as on the iPhone, not only the arrow.
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { open.toggle() } }
            #endif
        }
    }
}

// MARK: server

struct AdminServerPage: View {
    @ObservedObject var model: AdminModel
    let open: (AdminPlace) -> Void
    @StateObject private var acts = AdminActs()
    /// Whether what was said is about the test, which is further down.
    @State private var aboutTest = false

    var body: some View {
        AdminSpaceRead(model: model) { space in
            Form {
                Section { updates(space) } header: { AdminHead(AdminSpaceWords.updates) } footer: {
                    let note = Self.note(space), said = aboutTest ? "" : acts.said
                    if !note.isEmpty || !said.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            if !said.isEmpty { AdminSaid(said) }
                            if !note.isEmpty { Text(note).foregroundStyle(.quiet) }
                        }
                    }
                }
                Section {
                    AdminButton(AdminSpaceWords.test, AdminSpaceWords.testSub) {
                        aboutTest = true
                        acts.act { await model.testNotification() }
                    }
                    AdminRow(title: AdminSpaceWords.fix) { open(.repair) } lead: { EmptyView() }
                } header: { AdminHead(AdminSpaceWords.wrong) } footer: {
                    if aboutTest && !acts.said.isEmpty { AdminSaid(acts.said) }
                }
            }
            .formStyle(.grouped)
            .adminActs(acts)
            .refreshable { await model.load() }
        }
    }

    static func note(_ space: AdminSpace) -> String {
        if space.hosted { return AdminSpaceWords.hosted }
        if let pin = space.settings.update_pin, !pin.isEmpty { return AdminSpaceWords.pinned(pin) }
        let next = AdminSpaceWords.newer(space.update)
        return !next.isEmpty && space.update.major_held == true ? AdminSpaceWords.held(next) : ""
    }

    private func set(_ body: [String: Any], _ change: @escaping (inout AdminSpace.Settings) -> Void) {
        aboutTest = false
        acts.act { await model.setUpdates(body, change) }
    }

    private func line(_ title: String, _ end: String) -> some View {
        LabeledContent(title) { Text(end).foregroundStyle(.quiet) }
    }

    @ViewBuilder private func updates(_ space: AdminSpace) -> some View {
        let u = space.update, s = space.settings, auto = s.update_auto == true
        let version = line(AdminSpaceWords.version, u.build ?? "")
        if space.hosted {
            version
        } else if !(s.update_pin ?? "").isEmpty {
            version
            AdminButton(AdminSpaceWords.resume) { set(["update_pin": ""]) { $0.update_pin = "" } }
        } else {
            let next = AdminSpaceWords.newer(u), major = AdminSpaceWords.majorOf(u.semver)
            Toggle(AdminSpaceWords.auto, isOn: Binding { auto } set: { on in set(["update_auto": on]) { $0.update_auto = on } })
                .tint(.accentColor)
            // Only a server that waits to be told what to install needs asking.
            if !auto {
                Toggle(AdminSpaceWords.download, isOn: Binding { s.update_download == true } set: { on in set(["update_download": on]) { $0.update_download = on } })
                    .tint(.accentColor)
            }
            if !major.isEmpty {
                Picker(AdminSpaceWords.major, selection: Binding { !(s.update_major ?? "").isEmpty } set: { wait in
                    let to = wait ? major : ""
                    set(["update_major": to]) {
                        $0.update_major = to
                        $0.update?.major_held = false
                    }
                }) {
                    Text(AdminSpaceWords.majorYes).tag(false)
                    Text(AdminSpaceWords.majorNo).tag(true)
                }
            }
            version
            if !next.isEmpty { line(AdminSpaceWords.newVersion, next) } else if (u.checked_at ?? 0) > 0 { line(AdminSpaceWords.status, AdminSpaceWords.upToDate) }
        }
    }
}

// MARK: names and photos that won't open

struct AdminRepairPage: View {
    @ObservedObject var model: AdminModel
    @StateObject private var acts = AdminActs()

    var body: some View {
        Form {
            if !acts.said.isEmpty { Section { Text(acts.said) } }
            Section {
                Text(AdminSpaceWords.fixIntro)
                Text(AdminSpaceWords.fixLost)
                Text(AdminSpaceWords.fixGroups)
            }
            Section {
                AdminButton(AdminSpaceWords.fixGo, danger: true) { acts.ask(AdminSpaceWords.fixAsk) { await model.startWithNewKey() } }
            }
        }
        .formStyle(.grouped)
        .adminActs(acts)
    }
}
