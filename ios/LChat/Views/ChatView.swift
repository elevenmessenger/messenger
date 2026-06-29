import SwiftUI
import PhotosUI

struct ChatView: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store: ChatStore

    @State private var text = ""
    @State private var replyingTo: ChatMessage?
    @State private var pickerItem: PhotosPickerItem?
    @State private var pendingAttachment: Attachment?
    @State private var pendingPreview: UIImage?
    @State private var uploadingImage = false
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showLeave = false
    @State private var flashID: Int64?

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
            if pendingPreview != nil || uploadingImage {
                attachmentPreview
            }
            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .onChange(of: pickerItem) { _, item in stageImage(item) }

                TextField("Message", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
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
            }
            Text(uploadingImage ? "Uploading…" : "Photo ready").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if uploadingImage {
                ProgressView()
            } else {
                Button {
                    pendingAttachment = nil
                    pendingPreview = nil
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
        replyingTo = nil
    }

    private func stageImage(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            uploadingImage = true
            defer { uploadingImage = false; pickerItem = nil }
            guard let data = try? await item.loadTransferable(type: Data.self) else { return }
            pendingPreview = UIImage(data: data)
            if let att = await store.uploadImage(data, fileName: "image.jpg", fileType: nil) {
                pendingAttachment = att
            } else {
                pendingPreview = nil
            }
        }
    }
}
