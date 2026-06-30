import SwiftUI

// Start a new chat: pick one person for a DM, or several for a group (with an
// optional name). The thread key is generated and wrapped to each member natively
// (ThreadStore.createChat); the server dedupes DMs. On success the new thread opens.
struct NewChatView: View {
    @ObservedObject var store: ThreadStore
    @Environment(\.dismiss) private var dismiss
    let onCreated: (String) -> Void

    @State private var selected: Set<String> = []
    @State private var groupName = ""
    @State private var busy = false
    @State private var error: String?

    private var others: [RosterEntry] {
        store.roster.filter { $0.user_id != store.myUserId }
    }
    private var isGroup: Bool { selected.count >= 2 }

    var body: some View {
        NavigationStack {
            Form {
                if isGroup {
                    Section("Group name") {
                        TextField("Optional", text: $groupName)
                            .autocorrectionDisabled()
                    }
                }
                Section(header: Text(selected.isEmpty ? "Add people" : "\(selected.count) selected")) {
                    if others.isEmpty {
                        Text("No one else has joined this workspace yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(others, id: \.user_id) { person in
                        Button { toggle(person.user_id) } label: {
                            HStack(spacing: 12) {
                                Avatar(name: person.label, size: 32)
                                Text(person.label).foregroundStyle(.primary)
                                Spacer()
                                if selected.contains(person.user_id) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                                } else {
                                    Image(systemName: "circle").foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("New chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() }
                    else {
                        Button(isGroup ? "Create" : "Start") { create() }
                            .disabled(selected.isEmpty)
                    }
                }
            }
        }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func create() {
        busy = true
        error = nil
        Task {
            let id = await store.createChat(memberIDs: Array(selected),
                                            groupName: isGroup ? groupName : nil)
            busy = false
            if let id {
                onCreated(id)
                dismiss()
            } else {
                error = store.loadError ?? "Couldn't start the chat."
            }
        }
    }
}
