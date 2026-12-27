import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// 🤖 Phrase sign-in's two pieces of UI, one SwiftUI copy for iPhone and Mac
// — the native twins of home/web/static/phrasecard.js, drawn to the
// signed-off mockups (docs/onboarding-flows/phrase, screens B–D):
//
//   PhraseEntryView  the single masked field that signs in / unlocks / confirms
//   PhraseCardView   "Make your phrase" → "Save your phrase" → done
//
// No crypto and no network here: the host's closure does the real work
// (Phrase / HomeSync), so the same pieces serve the door, the sealed landing,
// the confirm step and Ways to unlock. Status renders inline (never a toast)
// and every state is words + an icon, never colour alone (WCAG 2.2 AA).
// iPhone controls are ≥44pt (boxes 48pt); the Mac uses large controls so
// every target stays ≥24pt.

/// Per-platform geometry for the phrase surfaces.
enum PhraseMetrics {
    #if os(iOS)
    static let boxHeight: CGFloat = 48
    static let rerollSize: CGFloat = 44
    static let boxRadius: CGFloat = 12
    #else
    static let boxHeight: CGFloat = 36
    static let rerollSize: CGFloat = 28
    static let boxRadius: CGFloat = 8
    #endif
}

/// One inline status line: an icon AND words (state is never colour alone).
struct PhraseStatusLine: View {
    enum Kind { case ok, error, busy, warn }
    let kind: Kind
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch kind {
            case .busy: ProgressView().controlSize(.small)
            case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .error: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            case .warn: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            }
            Text(text)
                .foregroundStyle(kind == .error ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.quiet))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

/// The hidden username a password manager files the phrase under — this
/// account's "Eleven account · K7QX" (decision 8, amended; Phrase.username).
/// In the hierarchy (AutoFill pairs fields it can see), but invisible,
/// untappable and silent to VoiceOver. Only the SAVE step has one: before
/// sign-in we don't know whose phrase is being typed.
struct PhraseUsernameField: View {
    let username: String
    var body: some View {
        TextField("", text: .constant(username))
            .textContentType(.username)
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// ---- the single phrase field ------------------------------------------------------

/// "Sign in with your phrase" / the sealed card's phrase unlock / the confirm
/// rung. `onSubmit` gets the CANONICAL phrase; throw a PhraseError
/// (.notMatched / .rateLimited count down locally — PhraseEntryGate) or an
/// error with a LocalizedError description for anything else.
public struct PhraseEntryView: View {
    let showsHeading: Bool
    let submitTitle: String
    let onSubmit: (String) async throws -> Void

    @State private var text = ""
    @State private var revealed = false
    @State private var busy = false
    @State private var status: (PhraseStatusLine.Kind, String)?
    @State private var gate = PhraseEntryGate()
    @FocusState private var focused: Bool
    @Environment(\.readableColors) private var readable
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(showsHeading: Bool = true, submitTitle: String = PhraseCopy.t("signin.submit"),
                onSubmit: @escaping (String) async throws -> Void) {
        self.showsHeading = showsHeading
        self.submitTitle = submitTitle
        self.onSubmit = onSubmit
    }

    private var canonical: String { Phrase.normalise(text) }

    /// At the largest text sizes "Show" goes under the box: beside it, it left
    /// room for about one word.
    private var boxAndShow: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsHeading {
                Text(PhraseCopy.t("signin.title"))
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(PhraseCopy.t("signin.sub"))
                    .font(.callout)
                    .foregroundStyle(.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(PhraseCopy.t("signin.label"))
                .font(.subheadline.weight(.medium))
            boxAndShow {
                Group {
                    if revealed {
                        TextField(PhraseCopy.t("signin.placeholder"), text: $text)
                    } else {
                        SecureField(PhraseCopy.t("signin.placeholder"), text: $text)
                    }
                }
                .textContentType(.password)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                #endif
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focused)
                .disabled(busy)
                .onSubmit(submit)
                .onChange(of: text) { _, _ in if status?.0 == .error { status = nil } }
                .accessibilityLabel(PhraseCopy.t("signin.label"))
                .overlay {
                    if status?.0 == .error {
                        RoundedRectangle(cornerRadius: 6).stroke(Color.red, lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                Button {
                    revealed.toggle()
                    focused = true
                } label: {
                    Text(revealed ? PhraseCopy.t("signin.hide") : PhraseCopy.t("signin.show"))
                        #if os(iOS)
                        // Inside the button, or only the word itself takes taps.
                        .frame(minWidth: PhraseMetrics.rerollSize, minHeight: PhraseMetrics.rerollSize)
                        .contentShape(Rectangle())
                        #endif
                }
                .controlSize(.large)
                .disabled(busy)
                .accessibilityLabel(revealed ? PhraseCopy.t("signin.hideLabel") : PhraseCopy.t("signin.showLabel"))
            }
            if let status {
                PhraseStatusLine(kind: status.0, text: status.1)
            }
            Button(action: submit) {
                Text(submitTitle).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(readable ? ReadableColor.accentFill : nil)
            .controlSize(.large)
            .disabled(busy || canonical.isEmpty)
            #if os(macOS)
            .keyboardShortcut(.defaultAction)
            #endif
        }
        .onAppear { focused = true }
    }

    private func submit() {
        let phrase = canonical
        guard !busy, !phrase.isEmpty else { focused = true; return }
        if gate.locked() {
            status = (.error, PhraseCopy.t("signin.rateLimited"))
            return
        }
        busy = true
        status = (.busy, PhraseCopy.t("signin.busy"))
        Task {
            do {
                try await onSubmit(phrase)
                gate.succeeded()
                busy = false
                status = nil
                // The phrase has done its job — it doesn't linger in the field.
                text = ""
                revealed = false
            } catch let e as PhraseError {
                busy = false
                // Not-matched / rate-limited count down locally; anything else
                // gets the web's plain fallback (phrasecard.js friendlyMessage)
                // — never saveMessage, whose words are about MAKING a phrase.
                status = (.error, gate.failed(e))
                focused = true
            } catch {
                busy = false
                status = (.error, (error as? LocalizedError)?.errorDescription ?? PhraseEntryGate.fallbackLine)
                focused = true
            }
        }
    }
}

// ---- "Make your phrase" ------------------------------------------------------------

/// The card's state, kept outside the view so "Back" from the save step (or
/// a detour through "Confirm it's you") returns to the boxes exactly as
/// they were.
@MainActor
public final class PhraseCardModel: ObservableObject {
    public enum Step { case edit, save, done }
    @Published public var state = PhraseWords.State.fresh()
    @Published public var step: Step = .edit
    @Published public var saving = false
    @Published public var status: String?
    @Published public var savedTick = false
    @Published var focus: Int?
    /// The account's password-manager tag (HomeSync.phraseAccountTag) — the
    /// save step's username, and what the save writes when the vault has none.
    @Published public var accountTag = ""

    public init() {}

    var strength: PhraseWords.Strength { state.strength }
    var phrase: String { state.canonical }

    func edit(_ i: Int, _ value: String) {
        guard i < state.slots.count, state.slots[i].text != value else { return }
        let before = state.slots.count
        let r = state.editing(i, to: value)
        state = r.state
        if r.state.slots.count != before || r.focus != i { focus = r.focus }
    }

    func reroll(_ i: Int) { state = state.rerolled(i) }
    func addWord() {
        state = state.addingRandom()
        focus = state.slots.count - 1
    }
    func remove(_ i: Int) {
        guard state.slots.count > 1 else { return }
        state = state.removing(i)
        focus = max(0, i - 1)
    }

    /// Empty every trace of the phrase once the card is finished with
    /// (saved, cancelled or dismissed) — the words don't linger in memory.
    public func wipe() {
        state = PhraseWords.State(slots: [], drawn: 0)
        step = .edit
        saving = false
        status = nil
        savedTick = false
        focus = nil
    }
}

/// Make → save → done. `onSave` gets the canonical phrase: derive, wrap,
/// register (throw a PhraseError to say what went wrong inline).
public struct PhraseCardView: View {
    @ObservedObject var model: PhraseCardModel
    /// "Replace your phrase" shows the honest replace note first (decision 9).
    let replacing: Bool
    let onSave: (String) async throws -> Void
    let onCancel: (() -> Void)?
    let onDone: () -> Void

    public init(model: PhraseCardModel, replacing: Bool = false,
                onSave: @escaping (String) async throws -> Void,
                onCancel: (() -> Void)? = nil, onDone: @escaping () -> Void) {
        self.model = model
        self.replacing = replacing
        self.onSave = onSave
        self.onCancel = onCancel
        self.onDone = onDone
    }

    public var body: some View {
        switch model.step {
        case .edit: PhraseEditStep(model: model, replacing: replacing, onCancel: onCancel)
        case .save: PhraseSaveStep(model: model, onSave: onSave)
        case .done: PhraseDoneStep(onDone: onDone)
        }
    }
}

private struct PhraseEditStep: View {
    @ObservedObject var model: PhraseCardModel
    let replacing: Bool
    let onCancel: (() -> Void)?
    @FocusState private var focused: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if replacing {
                Text(PhraseCopy.t("manage.replace.body"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            Text(PhraseCopy.t("card.title"))
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(PhraseCopy.t("card.why"))
                .fixedSize(horizontal: false, vertical: true)
            Text(PhraseCopy.t("card.intro"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            PhraseFlowLayout(spacing: 8) {
                ForEach(Array(model.state.slots.enumerated()), id: \.offset) { i, slot in
                    box(i, slot)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(PhraseCopy.t("card.title"))

            Button {
                model.addWord()
            } label: {
                Label(PhraseCopy.t("card.addWord"), systemImage: "plus")
            }
            .controlSize(.large)

            meter

            if model.state.slots.contains(where: { !$0.random }) {
                Text(PhraseCopy.t("card.typedHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                if let onCancel {
                    Button(PhraseCopy.t("card.cancel"), action: onCancel)
                        .controlSize(.large)
                        #if os(macOS)
                        .keyboardShortcut(.cancelAction)
                        #endif
                }
                Spacer(minLength: 0)
                Button {
                    if model.strength.ok { model.step = .save }
                } label: {
                    Text(PhraseCopy.t("card.continue")).frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.strength.ok)
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #endif
            }
        }
        .onChange(of: model.focus) { _, f in
            if let f { focused = f; model.focus = nil }
        }
    }

    private var meter: some View {
        let s = model.strength
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(s.ok ? Color.green : Color.orange)
                        .frame(width: geo.size.width * s.fraction)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: s.fraction)
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            PhraseStatusLine(kind: s.ok ? .ok : .warn,
                             text: s.ok ? PhraseCopy.t("card.meter.ok")
                                 : s.problems.map(PhraseCopy.problem).joined(separator: " "))
        }
    }

    @ViewBuilder private func box(_ i: Int, _ slot: PhraseWords.Slot) -> some View {
        let n = String(i + 1)
        HStack(spacing: 2) {
            TextField("", text: Binding(get: { slot.text }, set: { model.edit(i, $0) }))
                .textFieldStyle(.plain)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                // The default keyboard, not .asciiCapable: the web takes any
                // word the person types (accents, Greek, …), so the apps must too.
                .textInputAutocapitalization(.never)
                #endif
                .fixedSize()
                .frame(minWidth: 44)
                .focused($focused, equals: i)
                .onSubmit { if model.strength.ok { model.step = .save } }
                .onKeyPress(.delete) {
                    guard slot.text.isEmpty, model.state.slots.count > 1 else { return .ignored }
                    model.remove(i)
                    return .handled
                }
                .accessibilityLabel(PhraseCopy.t("card.wordLabel", ["n": n]))
                .accessibilityValue(slot.random ? slot.text : slot.text + ", " + PhraseCopy.t("card.yours"))
            if !slot.random {
                Text(PhraseCopy.t("card.yours"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true) // carried in the field's value
            }
            Button {
                model.reroll(i)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: PhraseMetrics.rerollSize, height: PhraseMetrics.rerollSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .help(PhraseCopy.t("card.newWord"))
            .accessibilityLabel(PhraseCopy.t("card.newWordFor", ["n": n]))
            #if os(iOS)
            // Software keyboards don't send Backspace from an empty field, so
            // the web's Backspace-in-an-empty-box (onKeyPress above, which
            // still serves hardware keyboards) needs a visible twin here.
            // iOS-only copy: it isn't in the shared PhraseCopy table.
            if slot.text.isEmpty, model.state.slots.count > 1 {
                Button {
                    model.remove(i)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: PhraseMetrics.rerollSize, height: PhraseMetrics.rerollSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Remove word \(n)")
            }
            #endif
        }
        .padding(.leading, 10)
        .frame(minHeight: PhraseMetrics.boxHeight)
        .background(slot.random ? Color.clear : Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: PhraseMetrics.boxRadius))
        .overlay(
            RoundedRectangle(cornerRadius: PhraseMetrics.boxRadius)
                .strokeBorder(Color.secondary.opacity(slot.random ? 0.45 : 0.8),
                              style: StrokeStyle(lineWidth: 1, dash: slot.random ? [] : [4, 3]))
        )
    }
}

private struct PhraseSaveStep: View {
    @ObservedObject var model: PhraseCardModel
    let onSave: (String) async throws -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PhraseUsernameField(username: Phrase.username(tag: model.accountTag))
            Text(PhraseCopy.t("save.title"))
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(PhraseCopy.t("save.body"))
                .fixedSize(horizontal: false, vertical: true)
            Text(model.phrase)
                .font(.title3.monospaced())
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                .fixedSize(horizontal: false, vertical: true)
            Text(PhraseCopy.t("save.fieldLabel"))
                .font(.subheadline.weight(.medium))
            HStack(spacing: 8) {
                // The same phrase in a NEW-password field, so the system's own
                // save prompt files it under "Eleven account" for this home —
                // the same Passwords entry the web uses (decision 11).
                // It can never take focus or a tap: a focused .newPassword
                // field invites Strong Password AutoFill, whose generated
                // value would replace the phrase the person just saved. It
                // stays enabled and in the hierarchy (a disabled field may not
                // be offered for saving) and VoiceOver still reads its label.
                // ⚠️ Verify on a real device that the system's save prompt
                // still appears with the field non-interactive — the
                // simulator's AutoFill doesn't exercise it.
                SecureField(PhraseCopy.t("save.fieldLabel"), text: .constant(model.phrase))
                    .textContentType(.newPassword)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focusable(false)
                    .allowsHitTesting(false)
                    .accessibilityLabel(PhraseCopy.t("save.fieldLabel"))
                    .accessibilityRespondsToUserInteraction(false)
                Button(copied ? PhraseCopy.t("save.copied") : PhraseCopy.t("save.copy"), action: copy)
                    .controlSize(.large)
                    .frame(minHeight: PhraseMetrics.rerollSize)
            }
            Text(PhraseCopy.t("save.pmHint"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(PhraseCopy.t("save.confirm"), isOn: $model.savedTick)
                #if os(macOS)
                .toggleStyle(.checkbox)
                .controlSize(.large)
                #endif
                .disabled(model.saving)
            if model.saving {
                PhraseStatusLine(kind: .busy, text: PhraseCopy.t("save.busy"))
            } else if let s = model.status {
                PhraseStatusLine(kind: .error, text: s)
            }
            HStack(spacing: 12) {
                Button(PhraseCopy.t("save.back")) {
                    model.status = nil
                    model.step = .edit
                }
                .controlSize(.large)
                .disabled(model.saving)
                #if os(macOS)
                .keyboardShortcut(.cancelAction) // Esc steps back, like the edit step's Cancel
                #endif
                Spacer(minLength: 0)
                Button(action: save) {
                    Text(PhraseCopy.t("save.submit")).frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.savedTick || model.saving)
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #endif
            }
        }
    }

    /// The phrase is a key, so the copy is as short-lived as the platform
    /// allows: on iPhone it stays on this device (no Universal Clipboard
    /// hand-off) and expires after 90 seconds; on the Mac it's marked
    /// concealed (nspasteboard.org) so clipboard managers don't keep history.
    private static let clipboardLifetime: TimeInterval = 90
    #if canImport(AppKit) && !canImport(UIKit)
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    #endif

    private func copy() {
        #if canImport(UIKit)
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: model.phrase]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(Self.clipboardLifetime)])
        #elseif canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.string, Self.concealedType], owner: nil)
        pb.setString(model.phrase, forType: .string)
        pb.setString("", forType: Self.concealedType)
        #endif
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func save() {
        guard model.savedTick, !model.saving else { return }
        model.saving = true
        model.status = nil
        let phrase = model.phrase
        Task {
            do {
                try await onSave(phrase)
                model.saving = false
                model.step = .done
            } catch let e as PhraseError {
                model.saving = false
                model.status = e.saveMessage
            } catch {
                model.saving = false
                model.status = (error as? LocalizedError)?.errorDescription ?? "Couldn’t save your phrase — try again."
            }
        }
    }
}

private struct PhraseDoneStep: View {
    let onDone: () -> Void
    @AccessibilityFocusState private var announced: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(PhraseCopy.t("save.done"))
                .font(.title3.weight(.semibold))
                .accessibilityFocused($announced)
            Text(PhraseCopy.t("save.doneSub"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onDone) {
                Text(PhraseCopy.t("save.doneBtn")).frame(minWidth: 140)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            #if os(macOS)
            .keyboardShortcut(.defaultAction)
            #endif
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .onAppear { announced = true }
    }
}

/// A wrapping row — the boxes read like a sentence and reflow at any text
/// size (Dynamic Type) instead of clipping.
struct PhraseFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal.width ?? .infinity, subviews)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(bounds.width, subviews) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                let fitted = CGSize(width: min(size.width, bounds.width), height: size.height)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - fitted.height) / 2),
                                  proposal: ProposedViewSize(fitted))
                x += fitted.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ maxWidth: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var cur = Row()
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let w = min(size.width, maxWidth)
            if !cur.items.isEmpty, cur.width + spacing + w > maxWidth {
                rows.append(cur)
                cur = Row()
            }
            cur.width += (cur.items.isEmpty ? 0 : spacing) + w
            cur.height = max(cur.height, size.height)
            cur.items.append(i)
        }
        if !cur.items.isEmpty { rows.append(cur) }
        return rows
    }
}
