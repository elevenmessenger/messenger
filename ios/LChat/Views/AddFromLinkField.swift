import LChatCore
import SwiftUI

// 🤖 "Add from a link" — paste an invite link into the iPhone app. Before
// this, iOS had no way in except tapping the link itself, so a member who
// signed in first (or whose tap didn't reach the app) hit a dead end: "Join
// a space in your browser first." The field only VALIDATES and hands the link
// on — the AddFromLinkConfirm card is still the confirming tap, exactly as
// for a link that arrived from outside the app.
//
// Pasting goes through SwiftUI's PasteButton (UIPasteControl underneath):
// the member's own tap on a system control is the permission, so iOS shows
// no "Allow Paste" prompt, and the app never reads the clipboard on its own.
// The control's label ("Paste") is the system's and can't be relabelled —
// that's part of what makes it trusted.
struct AddFromLinkField: View {
    /// A valid invite link, ready for the confirm card.
    let onLink: (String) -> Void
    /// Whether to show the heading (the paste sheet has its own title).
    var showsHeading = true

    @State private var text = ""
    // The "doesn't look like an invite" line waits for a paste, a submit or
    // Continue — not every keystroke of a half-typed address.
    @State private var showProblem = false
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var verdict: InviteLinkCheck { InviteLinkInput.check(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeading {
                Text(AddFromLinkCopy.addFromLinkTitle)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            // At the largest text sizes the field gets the whole width and
            // the Paste button drops beneath it.
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) { field; paste }
            } else {
                HStack(spacing: 8) { field; paste }
            }
            if showProblem, case .invalid(let problem) = verdict {
                // Red marks it with the icon only: system red footnote text
                // is about 3.5:1, under WCAG AA's 4.5:1, so the words stay
                // in the primary colour (and the icon means it's never
                // colour alone).
                Label {
                    Text(InviteLinkInput.message(problem))
                        .foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: submit) {
                Text(AddFromLinkCopy.continueButton).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(verdict == .empty)
        }
        .onChange(of: text) { _, _ in
            // Editing after a complaint withdraws it until the next try.
            if showProblem, verdict.link == nil { showProblem = false }
        }
    }

    private var field: some View {
        TextField(AddFromLinkCopy.fieldPrompt, text: $text)
            .textFieldStyle(.roundedBorder)
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .focused($focused)
            .onSubmit(submit)
            .accessibilityLabel(AddFromLinkCopy.fieldLabel)
    }

    private var paste: some View {
        PasteButton(payloadType: String.self) { strings in
            guard let pasted = strings.first else { return }
            Task { @MainActor in
                text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                submit()
            }
        }
        .labelStyle(.titleAndIcon)
        .buttonBorderShape(.roundedRectangle)
        .fixedSize()
    }

    private func submit() {
        switch verdict {
        case .empty:
            return
        case .valid(let link):
            showProblem = false
            focused = false
            text = ""
            onLink(link)
        case .invalid(let problem):
            showProblem = true
            // Inline lines must reach VoiceOver too, not just appear.
            AccessibilityNotification.Announcement(InviteLinkInput.message(problem)).post()
        }
    }
}

// 🤖 The spaces home's "+ ▸ Add from a link": the field in a small sheet.
// Picking a link only closes this sheet — the host presents the confirm card
// once it's gone (two sheets can't stack from one screen).
struct AddFromLinkPasteSheet: View {
    let onLink: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Paste the whole invite link someone sent you. You'll see which space it's for before anything joins.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    AddFromLinkField(onLink: { link in
                        onLink(link)
                        dismiss()
                    }, showsHeading: false)
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(AddFromLinkCopy.addFromLinkTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
