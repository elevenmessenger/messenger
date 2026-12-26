import SwiftUI

// 🤖 "Let this key open your spaces": the step behind "Fix this" in Ways to
// unlock (mockup 13), one copy for iPhone and Mac. PasskeyEntry.swift has the
// rules; the web's is home/web/static/homekeyfix.js.
struct KeyFixView: View {
    enum Result { case opens, gone, notNow, makePhrase }

    @StateObject private var model: KeyFixModel
    let canMakePhrase: Bool
    let finish: (Result) -> Void
    @AccessibilityFocusState private var lineFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    init(credentialID: String, anchor: @escaping () -> HomeAuthAnchor?, canMakePhrase: Bool,
         finish: @escaping (Result) -> Void) {
        self.canMakePhrase = canMakePhrase
        self.finish = finish
        _model = StateObject(wrappedValue: KeyFixModel {
            try await SavedKey.answer(credentialID: credentialID, anchor: anchor())
        } add: { kek in
            guard let session = HomeSessionStore.load() else { return .left }
            let how = try await PasskeyEntry.add(credentialID: credentialID, kek: kek, session: session) {
                HomeSessionStore.load()?.token == session.token
            }
            if how == .added || how == .there { // it may open a list set aside by a fresh start
                HeldList.keep(credentialID, kek: kek)
                Task { await HeldList.look() }
            }
            return how
        })
    }

    var body: some View {
        #if os(iOS)
        ScrollView { content.padding(24) }
            .readableColors()
            .presentationBackground(Color(uiColor: .systemBackground)) // the list shows through a half-height sheet
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            .interactiveDismissDisabled(model.busy)
        #else
        content.padding(28).frame(width: 420).readableColors()
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(LockoutCopy.t("keyfix.title"))
                .font(.title2.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(model.step == .phrase ? PhraseCopy.t("noprf.notice") : LockoutCopy.t("keyfix.line"))
                .foregroundStyle(.quiet)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($lineFocused)
            if model.failed { PhraseStatusLine(kind: .error, text: LockoutCopy.t("keyfix.failed")) }
            VStack(spacing: 8) {
                if model.step != .phrase || canMakePhrase { main }
                Button { finish(.notNow) } label: {
                    Text(LockoutCopy.t("fresh.no")).frame(maxWidth: .infinity, minHeight: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(ReadableColor.accentText)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
                .disabled(model.busy)
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: model.step) { _, step in if step == .phrase { lineFocused = true } }
        .onChange(of: model.failed) { _, failed in
            if failed { AccessibilityNotification.Announcement(LockoutCopy.t("keyfix.failed")).post() }
        }
    }

    private var main: some View {
        Button(action: go) {
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                else if model.step == .use, !typeSize.isAccessibilitySize { Image(systemName: "key.fill").accessibilityHidden(true) }
                Text(words).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: Self.height)
        }
        .buttonStyle(.borderedProminent)
        .tint(ReadableColor.accentFill)
        #if os(macOS)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        #endif
        .disabled(model.busy)
    }

    private var words: String {
        switch model.step {
        case .use: return LockoutCopy.t("keyfix.go")
        case .save: return SealedRecheck.tryAgain
        case .phrase: return PhraseCopy.t("make")
        }
    }

    #if os(iOS)
    private static let height: CGFloat = 48 // a half-height sheet is drawn a little smaller
    #else
    private static let height: CGFloat = 24
    #endif

    private func go() {
        guard model.step != .phrase else { return finish(.makePhrase) }
        Task {
            switch await model.go() {
            case .opens: finish(.opens)
            case .gone: finish(.gone)
            case nil: break
            }
        }
    }
}
