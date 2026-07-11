import SwiftUI

// 🤖 The native quick form ("Fill in a form instead"): every onboarding
// question at once, submitted as a fast-fill through
// ElevenConversationModel.applyQuickForm — the same verbs and step records the
// conversation would produce, after which the flow re-enters and walks itself
// to the finish. Native flows skip the sign-in (access is the Eleven account)
// and the photo step, so the primary button is Save, not Sign in: welcome asks
// only the name; setup adds the space name, email, invites, and the extras.
// Shared logic here; the hosts (ElevenChatScreen / ElevenConversationPane)
// present it as each platform's sheet.
public struct ElevenQuickFormView: View {
    @ObservedObject var model: ElevenConversationModel
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var spaceName: String
    @State private var email = ""
    @State private var membersInvite = true
    @State private var ai = true
    @State private var bots = true
    @State private var apps = true
    @State private var error: String?
    @State private var saving = false

    public init(model: ElevenConversationModel) {
        self.model = model
        _name = State(initialValue: model.instance.screenName)
        _spaceName = State(initialValue: model.quickFormSpaceName)
    }

    private var title: String {
        model.quickFormIsSetup ? "Set up your space" : "Introduce yourself"
    }

    public var body: some View {
        #if os(macOS)
        // Mac sheet chrome: title, the grouped form, then the button row —
        // Cancel left, the prominent default action right.
        VStack(spacing: 0) {
            Text(title)
                .font(.headline)
                .padding(.top, 14)
                .padding(.bottom, 4)
            formBody
                .formStyle(.grouped)
            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(saving)
            }
            .padding(12)
        }
        .frame(minWidth: 400, minHeight: model.quickFormIsSetup ? 540 : 220)
        #else
        NavigationStack {
            formBody
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: submit)
                            .disabled(saving)
                    }
                }
        }
        #endif
    }

    private var formBody: some View {
        Form {
            Section {
                TextField("Your name", text: $name)
                    .accessibilityLabel("Your name")
            }
            if model.quickFormIsSetup {
                Section("Your space") {
                    TextField("Space name", text: $spaceName)
                        .accessibilityLabel("Space name")
                    TextField("Contact email (optional)", text: $email)
                        .accessibilityLabel("Contact email (optional)")
                    #if os(iOS)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    #endif
                }
                Section {
                    Toggle("Members can invite people", isOn: $membersInvite)
                } footer: {
                    Text("Otherwise, new faces only arrive through you.")
                }
                Section("Extras") {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("AI", isOn: $ai)
                        // The one-line reassurance, right under the first (and
                        // scariest-sounding) switch.
                        Text("Everything essential works with any of these off — change your mind anytime in Admin.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Bots", isOn: $bots)
                    Toggle("Apps", isOn: $apps)
                }
            }
            if let error {
                // Inline, occupying layout — never a floating overlay; the
                // words carry the state (color is decoration, not the signal).
                Section {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(error)")
                }
            }
        }
    }

    private func submit() {
        // The same required checks the conversational steps enforce.
        if cleanNameAnswer(name).isEmpty {
            error = "Add your name to continue."
            return
        }
        if model.quickFormIsSetup, spaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            error = "Give your space a name to continue."
            return
        }
        saving = true
        var v = QuickFormValues()
        v.name = name
        v.spaceName = spaceName
        v.email = email
        v.membersInvite = membersInvite
        v.ai = ai
        v.bots = bots
        v.apps = apps
        Task { @MainActor in
            if let msg = await model.applyQuickForm(v) {
                error = msg
                saving = false
            } else {
                dismiss()
            }
        }
    }
}
