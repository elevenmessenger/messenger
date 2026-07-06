import LChatCore
import SwiftUI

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
                FeedList(instance: instance, thread: thread, myUserId: store.myUserId)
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
        .frame(width: 340)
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

// One thread's natively-folded feed. Own view so the ChatFeedModel's lifetime
// is tied (via .id above) to the picked thread.
private struct FeedList: View {
    @StateObject private var model: ChatFeedModel

    init(instance: SavedInstance, thread: ChatThread, myUserId: String) {
        _model = StateObject(wrappedValue: ChatFeedModel(instance: instance, thread: thread,
                                                         myUserId: myUserId))
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(model.messages) { m in
                row(m).id(m.id)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            // Follow the newest message, like the web feed's pin-to-bottom.
            .onChange(of: model.messages.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
            .onAppear {
                if let id = model.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(model.status)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(4)
                .background(.bar)
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    @ViewBuilder
    private func row(_ m: ChatFeedModel.Message) -> some View {
        VStack(alignment: m.mine ? .trailing : .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(m.name.isEmpty ? "?" : m.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(m.mine ? Color.accentColor : .secondary)
                Text(Date(timeIntervalSince1970: TimeInterval(m.at)), style: .time)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if m.edited {
                    Text("edited").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if let reply = m.replyName {
                Text("↩︎ \(reply)").font(.caption2).foregroundStyle(.secondary)
            }
            Text(m.text)
                .font(.callout)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: m.mine ? .trailing : .leading)
    }
}
