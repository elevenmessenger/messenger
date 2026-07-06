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
                FeedList(instance: instance, thread: thread, myUserId: store.myUserId,
                         isGroup: thread.kind == "group")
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

// One thread's natively-folded feed, rendered with the shared MessageBubble
// leaf view (LChatCore). Own view so the ChatFeedModel's lifetime is tied
// (via .id above) to the picked thread.
private struct FeedList: View {
    @StateObject private var model: ChatFeedModel
    private let isGroup: Bool
    // The message a quote-tap jumped to does a little dance so the eye lands on
    // it. danceTick retriggers the animation even for the same target.
    @State private var danceID: Int64?
    @State private var danceTick = 0

    init(instance: SavedInstance, thread: ChatThread, myUserId: String, isGroup: Bool) {
        _model = StateObject(wrappedValue: ChatFeedModel(instance: instance, thread: thread,
                                                         myUserId: myUserId))
        self.isGroup = isGroup
    }

    // The lightbox lives on MacAppState (RootView overlays it window-wide).
    @EnvironmentObject private var app: MacAppState

    var body: some View {
        ScrollViewReader { proxy in
            // A ScrollView + LazyVStack, NOT a List: List's NSTableView-backed
            // rows clip their bounds, which beheaded the wave animation — stack
            // children can overdraw their row freely.
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.messages.enumerated()), id: \.element.id) { i, m in
                        row(m, previous: i > 0 ? model.messages[i - 1] : nil, proxy: proxy)
                            .id(m.id)
                    }
                }
                .padding(.vertical, 6)
            }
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

    // Bubble row with run-grouping, mirroring the web feed: the sender name
    // shows once per run (groups only), and bubbles inside a run sit tighter
    // than bubbles that start one.
    @ViewBuilder
    private func row(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?,
                     proxy: ScrollViewProxy) -> some View {
        let startsRun = previous.map { $0.name != m.name || m.at - $0.at > 300 } ?? true
        HStack(spacing: 0) {
            if m.mine { Spacer(minLength: 48) }
            MessageBubble(message: m, showSender: isGroup && startsRun,
                          onJump: { target in jump(to: target, proxy: proxy) },
                          blobSource: { att in model.blobSource(att) },
                          onImageTap: { att, image, frame in
                              app.lightbox = LightboxItem(id: att.id, name: att.name,
                                                          image: image, sourceFrame: frame)
                          })
            if !m.mine { Spacer(minLength: 48) }
        }
        .padding(EdgeInsets(top: startsRun ? 8 : 2, leading: 10,
                            bottom: 2, trailing: 10))
        // The jumped-to bubble waves for attention — feet planted, up on its
        // tiptoes, an eager side-to-side wag held for a few beats before it
        // settles (a Minion in a sea of minions, not a jump). Every row runs
        // the animator on the shared tick, but non-targets wave by zero.
        .keyframeAnimator(initialValue: DancePose(), trigger: danceTick) { view, pose in
            let on = m.id == danceID
            view
                .rotationEffect(.degrees(on ? pose.angle : 0), anchor: .bottom)
                .scaleEffect(x: 1, y: on ? pose.scale : 1, anchor: .bottom)
        } keyframes: { _ in
            KeyframeTrack(\.angle) {           // the wave: eager, then settles
                CubicKeyframe(0, duration: 0.08)
                CubicKeyframe(5, duration: 0.11)
                CubicKeyframe(-5, duration: 0.12)
                CubicKeyframe(5, duration: 0.12)
                CubicKeyframe(-5, duration: 0.12)
                CubicKeyframe(4, duration: 0.12)
                CubicKeyframe(-3, duration: 0.12)
                CubicKeyframe(0, duration: 0.18)
            }
            KeyframeTrack(\.scale) {           // on tiptoes for the whole wave
                CubicKeyframe(1.04, duration: 0.14)
                CubicKeyframe(1.04, duration: 0.63)
                CubicKeyframe(1.0, duration: 0.2)
            }
        }
    }

    // The wave's animatable channels (wag + tiptoe stretch).
    private struct DancePose {
        var angle = 0.0
        var scale = 1.0
    }

    private func jump(to id: Int64, proxy: ScrollViewProxy) {
        guard model.messages.contains(where: { $0.id == id }) else { return }
        withAnimation { proxy.scrollTo(id, anchor: .top) }
        // Let the scroll land first, then dance.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            danceID = id
            danceTick += 1
        }
    }
}

