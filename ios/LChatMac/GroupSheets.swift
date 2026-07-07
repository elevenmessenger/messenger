import LChatCore
import SwiftUI

// 🤖 Group management (native): the members list with add-people, and rename.
// Key handling matches the web exactly — adding someone wraps the EXISTING
// thread key to their public key; renaming re-encrypts {name} under the
// thread key. The server never sees either in the clear.
struct MembersSheet: View {
    let store: ThreadStore
    let thread: ChatThread
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var note: String?

    private var members: [RosterEntry] {
        thread.members.compactMap { id in store.roster.first { $0.user_id == id } }
    }
    private var others: [RosterEntry] {
        store.roster.filter { !thread.members.contains($0.user_id) && !$0.label.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Members").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(members, id: \.user_id) { person in
                        row(person, selectable: false)
                    }
                    if !others.isEmpty {
                        Text("ADD PEOPLE")
                            .font(.system(size: 10, weight: .semibold)).kerning(0.5)
                            .foregroundStyle(.tertiary)
                            .padding(EdgeInsets(top: 12, leading: 8, bottom: 2, trailing: 0))
                        ForEach(others, id: \.user_id) { person in
                            row(person, selectable: true)
                        }
                    }
                }
            }
            .frame(maxHeight: 320)
            if let note {
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if !selected.isEmpty {
                Button {
                    busy = true
                    Task {
                        let added = await store.addMembers(thread, userIDs: Array(selected))
                        busy = false
                        selected = []
                        note = added.isEmpty ? "Couldn't add anyone — try again."
                                             : "Added \(added.count)."
                    }
                } label: {
                    if busy {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else {
                        Text("Add \(selected.count) to group").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
        }
        .padding(14)
        .frame(width: 300)
        .tint(ChatTheme.classic.accent.light)
    }

    private func row(_ person: RosterEntry, selectable: Bool) -> some View {
        Button {
            guard selectable else { return }
            if selected.contains(person.user_id) {
                selected.remove(person.user_id)
            } else {
                selected.insert(person.user_id)
            }
        } label: {
            HStack(spacing: 8) {
                NativeChatView.ThreadAvatar(title: person.label,
                                            source: store.avatarSource(for: person), size: 26)
                Text(person.label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if person.isAgent { AgentBadge(person.isAI ? "AI" : "BOT") }
                Spacer()
                if selectable {
                    Image(systemName: selected.contains(person.user_id)
                          ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected.contains(person.user_id)
                                         ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RenameGroupSheet: View {
    let store: ThreadStore
    let thread: ChatThread
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename Group").font(.system(size: 14, weight: .semibold))
            TextField("Group name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action: save) {
                    if busy { ProgressView().controlSize(.small) } else { Text("Rename") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { name = thread.title }
        .tint(ChatTheme.classic.accent.light)
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        busy = true
        Task {
            _ = await store.renameGroup(thread, to: trimmed)
            busy = false
            dismiss()
        }
    }
}
