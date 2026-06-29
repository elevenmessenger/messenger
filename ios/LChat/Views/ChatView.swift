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
    @State private var containerWidth: CGFloat = 0

    // Cap bubbles around three-quarters of the feed width (Messages-style), so
    // they read wide on a phone and don't stretch absurdly on a Mac window.
    private var maxBubbleWidth: CGFloat {
        min((containerWidth > 0 ? containerWidth : 390) * 0.78, 560)
    }

    init(session: Session) {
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
                composer
            }
            .navigationTitle(store.groupName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarMenu }
        }
        .task { await store.start() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            store.setAppActive(phase == .active)
        }
        .alert("Screen name", isPresented: $showRename) {
            TextField("Name", text: $renameText)
            Button("Save") { store.rename(renameText) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Leave this chat on this device?", isPresented: $showLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) {
                store.leave()
                app.leave()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll need your invite link to rejoin.")
        }
    }

    // MARK: Feed

    private var feed: some View {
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
                            maxBubbleWidth: maxBubbleWidth,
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
            .background(GeometryReader { g in
                Color.clear.preference(key: WidthKey.self, value: g.size.width)
            })
            .onPreferenceChange(WidthKey.self) { containerWidth = $0 }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.messages.last?.id) { _, _ in
                withAnimation { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
            }
            .onAppear {
                proxy.scrollTo(bottomAnchor, anchor: .bottom)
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
                    Image(systemName: "plus.circle")
                        .font(.system(size: 28))
                        .frame(width: 36, height: 36)
                }

                TextField("Message", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .disabled(!canSend)
                // Hardware keyboard (Mac/iPad): Return sends. Shift+Return isn't
                // matched, so the multiline field inserts a newline instead.
                .keyboardShortcut(.return, modifiers: [])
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
}

// Measures the feed width so bubbles can scale to it (Messages-style).
private struct WidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
