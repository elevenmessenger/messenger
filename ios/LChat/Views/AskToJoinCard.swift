import LChatCore
import SwiftUI

// 🤖 The open-join-link card inside AddFromLinkConfirm (docs/open-join-links.md,
// slice 3): your name (and a note for the admins, unless the link lets anyone
// straight in), then either straight into the space or a wait for an admin.
// The state and words are LChatCore's (JoinKnockModel, JoinKnockCopy), shared
// with the Mac's AddFromLinkSheet; this file only draws them.
struct AskToJoinCard<Face: View>: View {
    @ObservedObject var model: JoinKnockModel
    let spaceName: String
    @ViewBuilder let face: () -> Face
    let onClose: () -> Void

    @State private var name: String
    @State private var note = ""
    @FocusState private var nameFocused: Bool

    init(model: JoinKnockModel, spaceName: String, suggestedName: String,
         @ViewBuilder face: @escaping () -> Face, onClose: @escaping () -> Void) {
        self.model = model
        self.spaceName = spaceName
        self.face = face
        self.onClose = onClose
        _name = State(initialValue: String(suggestedName.prefix(JoinKnockCopy.nameLimit)))
    }

    var body: some View {
        VStack(spacing: 14) {
            switch model.phase {
            case .loading, .joining:
                face()
                ProgressView()
                    .padding(.vertical, 24)
                    .accessibilityLabel(model.phase == .joining ? "Joining" : "Loading")
            case .closed(let message):
                closed(message)
            case .form, .sending:
                form
            case .waiting:
                waiting
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.title3.bold())
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private var form: some View {
        let sending = model.phase == .sending
        return VStack(spacing: 14) {
            face()
            heading(JoinKnockCopy.title(mode: model.mode, spaceName: spaceName))
            line(JoinKnockCopy.body(mode: model.mode))
            VStack(alignment: .leading, spacing: 6) {
                Text(JoinKnockCopy.nameLabel).font(.subheadline.weight(.medium))
                TextField(JoinKnockCopy.nameLabel, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.name)
                    .submitLabel(.send)
                    .focused($nameFocused)
                    .onChange(of: name) { _, v in
                        if v.count > JoinKnockCopy.nameLimit { name = String(v.prefix(JoinKnockCopy.nameLimit)) }
                    }
                    .onSubmit(send)
                if JoinKnockCopy.wantsNote(model.mode) {
                    Text(JoinKnockCopy.noteLabel)
                        .font(.subheadline.weight(.medium))
                        .padding(.top, 6)
                    TextField(JoinKnockCopy.notePrompt, text: $note, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                        .accessibilityLabel(JoinKnockCopy.noteLabel)
                        .onChange(of: note) { _, v in
                            if v.count > JoinKnockCopy.noteLimit { note = String(v.prefix(JoinKnockCopy.noteLimit)) }
                        }
                }
            }
            .disabled(sending)
            if let error = model.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            Button(action: send) {
                HStack(spacing: 6) {
                    if sending { ProgressView().controlSize(.small) }
                    Text(sending ? JoinKnockCopy.sending(mode: model.mode) : JoinKnockCopy.send(mode: model.mode))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(sending || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", action: onClose)
                .disabled(sending)
        }
        .onAppear { if name.isEmpty { nameFocused = true } }
    }

    private var waiting: some View {
        VStack(spacing: 14) {
            face()
            heading(JoinKnockCopy.waitingTitle)
            line(JoinKnockCopy.waitingBody)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Button("Close", action: onClose)
                .padding(.top, 4)
        }
    }

    private func closed(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            // The message is the whole story (closed link, declined, expired).
            line(message.isEmpty ? JoinKnockCopy.closed(reason: "closed") : message)
            Button("Close", action: onClose)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
    }

    private func send() {
        guard model.phase == .form else { return }
        Task { await model.send(name: name, note: note) }
    }
}
