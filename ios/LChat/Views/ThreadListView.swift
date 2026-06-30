import SwiftUI

// The native thread sidebar for one instance (the content column): DMs, groups and
// Notes, each with a decrypted name + last-message preview. Selecting one opens its
// feed in the detail column. The ThreadStore does the native ECIES unwrap + preview
// decryption; this view is just presentation + selection.
struct ThreadListView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var store: ThreadStore
    @Binding var threadID: String?
    @State private var showNew = false

    var body: some View {
        List(selection: $threadID) {
            ForEach(store.threads) { t in
                row(t).tag(t.id)
            }
        }
        .listStyle(.plain)
        .overlay { if store.loading && store.threads.isEmpty { ProgressView() } }
        .overlay { if !store.loading && store.threads.isEmpty { empty } }
        .navigationTitle(store.instanceName.isEmpty ? store.instance.displayName : store.instanceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("New chat")
            }
        }
        .sheet(isPresented: $showNew) {
            NewChatView(store: store) { newID in threadID = newID }
        }
        .refreshable { await load() }
        // Keyed on the instance: when the store swaps in place (switching workspace),
        // SwiftUI reuses this view, so an un-keyed .task would not re-fire and the new
        // workspace's threads would never load.
        .task(id: store.instance.id) { await load() }
        .onChange(of: threadID) { _, id in
            if let id, let t = store.threads.first(where: { $0.id == id }) { store.markRead(t) }
        }
    }

    private func row(_ t: Thread) -> some View {
        HStack(spacing: 12) {
            Avatar(name: t.title, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(t.title).font(.headline).lineLimit(1)
                    Spacer()
                    if t.lastAt > 0 {
                        Text(relTime(t.lastAt)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    Text(t.preview.isEmpty ? " " : t.preview)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if t.unread {
                        Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray").font(.system(size: 36)).foregroundStyle(.secondary)
            Text("No chats yet").font(.headline)
            Text("Tap the compose button to start one.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showNew = true } label: { Text("New chat").frame(maxWidth: 200) }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    private func load() async {
        await store.refresh()
        app.note(id: store.instance.id, myUserId: store.myUserId, groupName: store.instanceName)
    }
}

// A compact "last activity" label — mirrors relTime in web/static/chat.js.
private func relTime(_ sec: Int64) -> String {
    guard sec > 0 else { return "" }
    let d = Date(timeIntervalSince1970: TimeInterval(sec))
    let cal = Calendar.current
    if cal.isDateInToday(d) {
        return d.formatted(date: .omitted, time: .shortened)
    }
    if cal.isDateInYesterday(d) { return "Yesterday" }
    if let days = cal.dateComponents([.day], from: d, to: Date()).day, days < 7 {
        return d.formatted(.dateTime.weekday(.abbreviated))
    }
    return d.formatted(.dateTime.day().month(.twoDigits))
}
