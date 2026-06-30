import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store: ChatStore

    @State private var text = ""
    @State private var replyingTo: ChatMessage?
    @State private var pickerItem: PhotosPickerItem?
    @State private var pendingAttachment: Attachment?
    @State private var pendingPreview: UIImage?
    @State private var pendingName: String?
    @State private var uploadingAttachment = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showLeave = false
    @State private var flashID: Int64?
    @State private var dropTargeted = false
    @FocusState private var composerFocused: Bool

    let chat: SavedChat

    private var isMac: Bool { ProcessInfo.processInfo.isMacCatalystApp }

    init(chat: SavedChat) {
        self.chat = chat
        // chat.session is only nil if the saved URL is malformed; fall back to an
        // unreachable session so the view shows an error rather than crashing.
        let session = chat.session ?? Session(
            baseURL: URL(string: "https://invalid.invalid")!, token: "", keyB64: "", name: chat.name)
        _store = StateObject(wrappedValue: ChatStore(session: session))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !store.connected {
                    Text("Reconnecting…")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(.yellow.opacity(0.25))
                }
                feed
                if !store.typingNames.isEmpty {
                    typingIndicator
                }
                composer
            }
            // Beat a typing hint to others while there's text in the composer.
            .onChange(of: text) { _, new in
                store.composerChanged(isEmpty: new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            // On the Mac there's no soft keyboard to worry about, so focus the
            // composer on entry — the Return-to-send shortcut then works without
            // first clicking into the field. On iOS we leave it unfocused so the
            // keyboard doesn't immediately cover the feed.
            .onAppear { if isMac { composerFocused = true } }
            // On the Mac the name shows in the native titlebar, so don't repeat it
            // in the nav bar (which carries just the back chevron + menu there).
            .navigationTitle(isMac ? "" : store.groupName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarMenu }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .background(Color.accentColor.opacity(0.06))
                        .allowsHitTesting(false)
                        .ignoresSafeArea()
                }
            }
            .onDrop(of: [.item], isTargeted: $dropTargeted) { providers in handleDrop(providers) }
            .background(EdgeSwipeBack { goBack() })
            #if targetEnvironment(macCatalyst)
            .background(MacWindowTitle(title: store.groupName))
            #endif
        }
        .task { await store.start() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            store.setAppActive(phase == .active)
            if phase != .active { app.markSeen(store.latestId, in: chat) }
        }
        .onDisappear { app.markSeen(store.latestId, in: chat) }
        .alert("Screen name", isPresented: $showRename) {
            TextField("Name", text: $renameText)
            Button("Save") { store.rename(renameText); app.setName(store.session.name, for: chat) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Leave this chat?", isPresented: $showLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { leaveChat() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes it from this device. You'll need the invite link to rejoin.")
        }
    }

    // MARK: Feed

    private var feed: some View {
        GeometryReader { geo in
            // Cap bubbles at ~78% of the feed width (Messages-style), so they read
            // wide on a phone yet don't stretch the whole way across a Mac window.
            let maxBubble = min(geo.size.width * 0.78, 560)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        if let err = store.loadError {
                            Text(err).font(.callout).foregroundStyle(.secondary).padding()
                        }
                        ForEach(store.messages) { msg in
                            MessageRow(
                                msg: msg,
                                store: store,
                                replyCount: store.replyCount(for: msg.id),
                                flashing: flashID == msg.id,
                                maxBubbleWidth: maxBubble,
                                onReply: { startReply($0) },
                                onTapQuote: { scrollTo($0, proxy: proxy) }
                            )
                            .id(msg.id)
                        }
                        Color.clear.frame(height: 1).id(bottomAnchor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: store.messages.last?.id) { _, _ in
                    withAnimation { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
                }
                // Resizing the window reflows the bubbles; re-pin to the bottom so
                // the view doesn't drift around mid-resize.
                .onChange(of: geo.size) { _, _ in
                    proxy.scrollTo(bottomAnchor, anchor: .bottom)
                }
                .onAppear {
                    proxy.scrollTo(bottomAnchor, anchor: .bottom)
                }
            }
        }
    }

    private let bottomAnchor = "bottom"

    private func scrollTo(_ id: Int64, proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo(id, anchor: .center) }
        flashID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if flashID == id { flashID = nil }
        }
    }

    // Subtle "… is typing" line between the feed and the composer.
    private var typingIndicator: some View {
        Text(typingSummary(store.typingNames))
            .font(.caption)
            .italic()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 6) {
            if let replyingTo {
                replyBanner(replyingTo)
            }
            if pendingAttachment != nil || uploadingAttachment {
                attachmentPreview
            }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button { showPhotos = true } label: { Label("Photo Library", systemImage: "photo") }
                    Button { showFiles = true } label: { Label("Choose File…", systemImage: "doc") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 32, height: 32)
                        .background(Color(.secondarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)

                // A rounded, grey, growing field reads as a native chat composer on
                // both iOS and the Mac (the default bordered style looks like a form).
                TextField("Message", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .focused($composerFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5))
                    // Desktop convention (matches the web composer): a bare Return
                    // sends, Shift+Return inserts a newline. We intercept the key on
                    // the field itself rather than via a Button keyboardShortcut —
                    // a focused multiline field swallows the Button's shortcut, which
                    // is what made Return need a second press. Touch keyboards keep
                    // Return as a newline (the send button sends there), so only the
                    // Mac opts in.
                    .onKeyPress(.return, phases: .down) { press in
                        guard isMac, press.modifiers.isEmpty else { return .ignored }
                        if canSend { send() }
                        return .handled
                    }

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
        .photosPicker(isPresented: $showPhotos, selection: $pickerItem, matching: .images)
        .onChange(of: pickerItem) { _, item in stagePhoto(item) }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { stageFile(url) }
        }
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingAttachment != nil
    }

    private func replyBanner(_ msg: ChatMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(msg.payload.name)").font(.caption.weight(.semibold))
                Text(replySnippet(msg.payload)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { replyingTo = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
        }
        .padding(8)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private var attachmentPreview: some View {
        HStack(spacing: 8) {
            if let img = pendingPreview {
                Image(uiImage: img).resizable().scaledToFill()
                    .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "doc.fill")
                    .font(.title2).foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
            Text(uploadingAttachment ? "Uploading…" : (pendingName ?? "Ready"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if uploadingAttachment {
                ProgressView()
            } else {
                Button {
                    pendingAttachment = nil
                    pendingPreview = nil
                    pendingName = nil
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
            }
        }
        .padding(8)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    @ToolbarContentBuilder
    private var toolbarMenu: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { goBack() } label: {
                Image(systemName: "chevron.backward")
            }
            .accessibilityLabel("All chats")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Text("Signed in as \(store.session.name)")
                Button { renameText = store.session.name; showRename = true } label: {
                    Label("Change screen name", systemImage: "pencil")
                }
                Button(role: .destructive) { showLeave = true } label: {
                    Label("Leave chat", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    // MARK: Actions

    // Back to the chat list: stop the socket and record what we've seen so the
    // list's unread badge clears.
    private func goBack() {
        store.disconnect()
        app.close(lastSeenId: store.latestId)
    }

    // Remove this chat from the device entirely.
    private func leaveChat() {
        store.disconnect()
        app.remove(chat)
        app.current = nil
    }

    private func startReply(_ msg: ChatMessage) {
        replyingTo = msg
    }

    private func send() {
        let replyMeta = replyingTo.map {
            ReplyTo(id: $0.id, name: $0.payload.name, snippet: replySnippet($0.payload))
        }
        store.send(text: text, attachment: pendingAttachment, replyTo: replyMeta)
        text = ""
        pendingAttachment = nil
        pendingPreview = nil
        pendingName = nil
        replyingTo = nil
        // Keep the composer focused so you can fire off several messages in a row
        // without clicking back into the field after each send. Tapping the send
        // button resigns the field's first responder, so re-assert focus on the
        // next runloop tick — setting it inline here gets clobbered by the tap.
        DispatchQueue.main.async { composerFocused = true }
    }

    // Shared staging: show a preview, encrypt + upload, then arm the attachment.
    private func stage(data: Data, fileName: String, fileType: String?, preview: UIImage?) {
        Task {
            uploadingAttachment = true
            defer { uploadingAttachment = false }
            pendingPreview = preview
            pendingName = fileName
            if let att = await store.uploadAttachment(data, fileName: fileName, fileType: fileType) {
                pendingAttachment = att
            } else {
                pendingPreview = nil
                pendingName = nil
            }
        }
    }

    private func stagePhoto(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            pickerItem = nil
            guard let data = try? await item.loadTransferable(type: Data.self) else { return }
            stage(data: data, fileName: "image.jpg", fileType: nil, preview: UIImage(data: data))
        }
    }

    private func stageFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
        let preview = (type?.hasPrefix("image/") ?? false) ? UIImage(data: data) : nil
        stage(data: data, fileName: url.lastPathComponent, fileType: type, preview: preview)
    }

    // Drag-and-drop a file or image onto the chat: stage it for the next send,
    // exactly like the picker. Finder/Files drops arrive as a file (read its
    // bytes before the temp copy is reclaimed); a dragged image may be raw data.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, _ in
                guard let url, let data = try? Data(contentsOf: url) else { return }
                let name = url.lastPathComponent
                let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                let preview = (type?.hasPrefix("image/") ?? false) ? UIImage(data: data) : nil
                Task { @MainActor in stage(data: data, fileName: name, fileType: type, preview: preview) }
            }
            return true
        }
        if provider.canLoadObject(ofClass: UIImage.self) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data else { return }
                Task { @MainActor in stage(data: data, fileName: "image.jpg", fileType: nil, preview: UIImage(data: data)) }
            }
            return true
        }
        return false
    }
}
