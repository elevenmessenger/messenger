import LChatCore
import SwiftUI

// THE takeover surface (docs/native-chat.md): a native thread list beside the
// native feed — the Mac's main chat view once an instance has its native
// identity. The webview stays one toggle away (View ▸ Use Web App) for what
// still lives there: mini-apps, admin, profile editing, joining.
struct NativeChatView: View {
    let instance: SavedInstance
    @StateObject private var store: ThreadStore
    @State private var selectedID: String?
    // One instance-wide socket keeps the SIDEBAR live: the hub fans every
    // thread's frames to us anyway, so any stored-message activity just
    // schedules a (debounced) roster/thread refresh for previews + unread.
    @State private var liveSocket: ChatSocket?
    @State private var refreshPending = false

    init(instance: SavedInstance) {
        self.instance = instance
        _store = StateObject(wrappedValue: ThreadStore(instance: instance))
    }

    var body: some View {
        HStack(spacing: 0) {
            threadList
                .frame(width: 264)
            Divider()
            feed
        }
        .background(.background)
        .task {
            await store.refresh()
            if selectedID == nil {
                selectedID = store.threads.first(where: { !$0.hidden })?.id
            }
            startLive()
        }
        .onDisappear { liveSocket?.stop() }
    }

    private var selectedThread: ChatThread? {
        store.threads.first { $0.id == selectedID }
    }

    @ViewBuilder private var feed: some View {
        if let thread = selectedThread {
            NativeFeedView(instance: instance, thread: thread, myUserId: store.myUserId,
                           isGroup: thread.kind == "group", roster: store.roster,
                           mentionAvatar: { [weak store] uid in
                               store.flatMap { s in
                                   s.roster.first { $0.user_id == uid }.flatMap(s.avatarSource(for:))
                               }
                           })
                // Key on the thread AND its key: a re-wrapped thread must
                // rebuild the model, same rule as FeedWebCache's seedKey.
                .id(thread.id + "|" + thread.threadKeyB64)
        } else {
            VStack(spacing: 10) {
                Text(store.loading ? "Loading chats…" : (store.loadError ?? "Pick a chat."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // ---- the thread list ---------------------------------------------------

    private var threadList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(store.threads.filter { !$0.hidden }) { thread in
                    threadRow(thread)
                }
            }
            .padding(6)
        }
    }

    private func threadRow(_ t: ChatThread) -> some View {
        Button {
            selectedID = t.id
            store.markRead(t)
        } label: {
            HStack(spacing: 10) {
                ThreadAvatar(title: t.title, source: t.avatar)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if t.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(.tertiary)
                        }
                        Text(t.title)
                            .font(.system(size: 14, weight: t.unread ? .bold : .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if t.lastAt > 0 {
                            Text(chatDayLabel(t.lastAt) == "Today" ? chatTime(t.lastAt)
                                                                    : chatDayLabel(t.lastAt))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    HStack(spacing: 5) {
                        Text(t.preview)
                            .font(.system(size: 12, weight: t.unread ? .medium : .regular))
                            .foregroundStyle(t.unread ? .primary : .secondary)
                            .lineLimit(2, reservesSpace: true)
                        Spacer(minLength: 0)
                        if t.unread {
                            Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(t.id == selectedID ? Color.accentColor.opacity(0.16) : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // A chat's face for the list: the decrypted group/person photo, else the
    // stable-hue initial circle (the same fallback the rail and mentions use).
    private struct ThreadAvatar: View {
        let title: String
        let source: AvatarSource?

        @State private var image: PlatformImage?

        var body: some View {
            ZStack {
                if let image {
                    Image(platform: image).resizable().scaledToFill()
                } else {
                    Circle().fill(Color(hue: Self.hue(title), saturation: 0.55, brightness: 0.78))
                    Text(title.first.map { String($0).uppercased() } ?? "?")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(Circle())
            .task(id: source?.blobID) {
                guard let source else { return }
                if let hit = BlobImageLoader.shared.cached(source.blobID) {
                    image = hit
                    return
                }
                image = await BlobImageLoader.shared.image(source)
            }
        }

        private static func hue(_ s: String) -> Double {
            var h: UInt64 = 5381
            for b in s.utf8 { h = (h &* 33) &+ UInt64(b) }
            return Double(h % 360) / 360.0
        }
    }

    // ---- live sidebar ------------------------------------------------------

    private func startLive() {
        guard liveSocket == nil, let base = instance.baseURL else { return }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { frame in
            // Any stored-message mutation anywhere in the instance refreshes
            // the sidebar (previews, ordering, unread) — debounced so a burst
            // is one refresh.
            guard frame.ephemeral != true,
                  ["msg", "edit", "delete"].contains(frame.type) else { return }
            scheduleRefresh()
        }
        socket?.start()
        liveSocket = socket
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            refreshPending = false
            Task { await store.refresh() }
        }
    }
}
