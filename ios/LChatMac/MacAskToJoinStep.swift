import LChatCore
import SwiftUI

// 🤖 The Mac's open-join-link step inside AddFromLinkSheet (the iOS
// AskToJoinCard's twin; docs/open-join-links.md slice 3): your name, a note
// for the admins unless the link lets anyone straight in, then either into
// the space or a wait for an admin. State and words are LChatCore's
// (JoinKnockModel, JoinKnockCopy); this file only draws them.
struct MacAskToJoinStep: View {
    @StateObject private var model: JoinKnockModel
    let spaceName: String
    /// The finished space (approved, or let straight in).
    let onJoined: (SavedInstance) -> Void
    let onClose: () -> Void

    @State private var name: String
    @State private var note = ""

    init(link: AskLink, spaceName: String, suggestedName: String,
         onJoined: @escaping (SavedInstance) -> Void, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: JoinKnockModel(link: link))
        self.spaceName = spaceName
        self.onJoined = onJoined
        self.onClose = onClose
        _name = State(initialValue: String(suggestedName.prefix(JoinKnockCopy.nameLimit)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.phase {
            case .loading, .joining:
                HStack {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(model.phase == .joining ? "Joining" : "Loading")
                    Spacer()
                }
                .padding(.vertical, 20)
            case .closed(let message):
                secondary(message.isEmpty ? JoinKnockCopy.closed(reason: "closed") : message)
                HStack {
                    Spacer()
                    Button("Close", action: onClose)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            case .form, .sending:
                form
            case .waiting:
                waiting
            }
        }
        .task {
            model.onJoined = onJoined
            await model.start()
        }
        .onDisappear { model.stop() } // the request stays parked; the app's foreground check finishes it
    }

    private func secondary(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var form: some View {
        let sending = model.phase == .sending
        return VStack(alignment: .leading, spacing: 12) {
            Text(JoinKnockCopy.title(mode: model.mode, spaceName: spaceName))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            secondary(JoinKnockCopy.body(mode: model.mode))
            TextField(JoinKnockCopy.nameLabel, text: $name)
                .textFieldStyle(.roundedBorder)
                .textContentType(.name)
                .accessibilityLabel(JoinKnockCopy.nameLabel)
                .onChange(of: name) { _, v in
                    if v.count > JoinKnockCopy.nameLimit { name = String(v.prefix(JoinKnockCopy.nameLimit)) }
                }
                .onSubmit(send)
            if JoinKnockCopy.wantsNote(model.mode) {
                Text(JoinKnockCopy.noteLabel)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                TextField(JoinKnockCopy.notePrompt, text: $note, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .accessibilityLabel(JoinKnockCopy.noteLabel)
                    .onChange(of: note) { _, v in
                        if v.count > JoinKnockCopy.noteLimit { note = String(v.prefix(JoinKnockCopy.noteLimit)) }
                    }
            }
            if let error = model.error {
                // Red on the icon only (WCAG AA contrast), never colour alone.
                Label {
                    Text(error).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .disabled(sending)
                Spacer()
                Button(action: send) {
                    HStack(spacing: 6) {
                        if sending { ProgressView().controlSize(.small) }
                        Text(sending ? JoinKnockCopy.sending(mode: model.mode) : JoinKnockCopy.send(mode: model.mode))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(sending || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(sending)
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(JoinKnockCopy.waitingTitle)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            secondary(JoinKnockCopy.waitingBody)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            HStack {
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func send() {
        guard model.phase == .form else { return }
        Task { await model.send(name: name, note: note) }
    }
}
