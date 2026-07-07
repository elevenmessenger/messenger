import LChatCore
import SwiftUI
import AVFoundation

// The commit-4 debug surface (docs/native-chat.md): the native pipeline —
// native identity → thread-key unwrap → history fetch + WebSocket → on-device
// decrypt (ChatFeedModel) — rendered BESIDE the webview feed, so the two can be
// diffed live while the native side grows one message type at a time. Toggled
// from Servers ▸ Native Feed (Debug); deliberately spartan (this is a
// verification surface, not the real bubbles).
struct NativeFeedDebugPane: View {
    let instance: SavedInstance
    @StateObject private var store: ThreadStore
    @State private var selectedID: String?

    init(instance: SavedInstance) {
        self.instance = instance
        _store = StateObject(wrappedValue: ThreadStore(instance: instance))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let thread = store.threads.first(where: { $0.id == selectedID }) {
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
                Spacer()
                Text(store.loading ? "Loading chats…" : (store.loadError ?? "Pick a chat above."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding()
                Spacer()
            }
        }
        .frame(width: 480)
        .background(.background)
        .task {
            await store.refresh()
            if selectedID == nil { selectedID = store.threads.first(where: { !$0.hidden })?.id }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("NATIVE")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            Picker("Chat", selection: $selectedID) {
                ForEach(store.threads.filter { !$0.hidden }) { t in
                    Text(t.title).tag(Optional(t.id))
                }
            }
            .labelsHidden()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

