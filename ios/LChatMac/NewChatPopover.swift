import LChatCore
import SwiftUI

// Start a chat from the native sidebar, iMessage-style like the iOS picker:
// click a person and the DM starts immediately (the server dedupes, so an
// existing DM just opens); tick people + name for a group. All key wrapping is
// native (ThreadStore.createChat — a fresh thread key ECIES-wrapped to every
// member).
struct NewChatPopover: View {
    @ObservedObject var store: ThreadStore
    let onCreated: (String) -> Void

    @State private var groupMode = false
    @State private var selected: Set<String> = []
    @State private var groupName = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { ChatTheme.classic.accent.resolved(scheme) }

    private var others: [RosterEntry] {
        store.roster.filter { $0.user_id != store.myUserId && !$0.label.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(groupMode ? "New group" : "New chat")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(groupMode ? "Single chat" : "New group…") {
                    groupMode.toggle()
                    selected = []
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            }
            if groupMode {
                TextField("Group name (optional)", text: $groupName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
            }
            Divider()
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(others, id: \.user_id) { person in
                        personRow(person)
                    }
                }
            }
            .frame(maxHeight: 260)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(.red)
            }
            if groupMode {
                Button {
                    create(Array(selected), name: groupName)
                } label: {
                    if busy {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else {
                        Text("Create group").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty || busy)
            }
        }
        .padding(12)
        .frame(width: 260)
        // The web app's accent, not system blue — the Create button, the mode
        // link and the checkmarks all follow it.
        .tint(accent)
    }

    private func personRow(_ person: RosterEntry) -> some View {
        Button {
            if groupMode {
                if selected.contains(person.user_id) {
                    selected.remove(person.user_id)
                } else {
                    selected.insert(person.user_id)
                }
            } else {
                create([person.user_id], name: nil)
            }
        } label: {
            HStack(spacing: 8) {
                NativeChatView.ThreadAvatar(title: person.label,
                                            source: store.avatarSource(for: person), size: 26)
                Text(person.label)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                if person.isAgent {
                    Text("BOT")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
                if groupMode {
                    Image(systemName: selected.contains(person.user_id)
                          ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected.contains(person.user_id)
                                         ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle()) // whole row taps (the PR #258 lesson)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func create(_ memberIDs: [String], name: String?) {
        busy = true
        error = nil
        Task {
            let threadID = await store.createChat(memberIDs: memberIDs, groupName: name)
            busy = false
            if let threadID {
                onCreated(threadID)
            } else {
                error = store.loadError ?? "Couldn't start the chat."
            }
        }
    }
}
