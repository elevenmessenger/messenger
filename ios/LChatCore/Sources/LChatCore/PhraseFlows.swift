import AuthenticationServices
import SwiftUI

// 🤖 Phrase sign-in's managed flows, one SwiftUI copy for iPhone and Mac:
//
//   PhraseConfirmView  "Confirm it's you" — re-runs a door the account has
//                      and keeps ONLY the ceremony proof (the session stays
//                      as it is): the phrase, a passkey, Apple, an email code
//   PhraseMakeSheet    Add / Replace / Make a phrase: the confirm step when
//                      the proof pocket can't cover making one, then the card
//   WaysToUnlockView   the account menu's "Ways to unlock" (was "Your
//                      devices"): devices, keys in a password manager, the
//                      phrase — the web's G screen
//
// Adding or removing a phrase is adding/removing a way in, so it spends a
// fresh ceremony proof (home/phrase.go); a link token alone never may. The
// proof lives in memory only (HomeCeremonyProof).

/// What a platform lends the confirm step.
public struct PhraseConfirmDoors {
    public enum Apple {
        case none
        /// iPhone: Apple's own sheet (SignInWithAppleButton), nonce-bound.
        case native
        /// Mac (Developer ID can't hold the native entitlement): Apple's web
        /// flow, answering the identity token.
        case web(() async throws -> String)
    }
    /// The window a passkey sheet presents from (nil = no passkey rung here).
    public var passkeyAnchor: (() -> HomeAuthAnchor?)?
    public var apple: Apple
    /// "iPhone" / "Mac" — the remembered line's noun.
    public var deviceNoun: String

    public init(passkeyAnchor: (() -> HomeAuthAnchor?)?, apple: Apple,
                deviceNoun: String = HomeDeviceKey.deviceNoun) {
        self.passkeyAnchor = passkeyAnchor
        self.apple = apple
        self.deviceNoun = deviceNoun
    }
}

// ---- "Confirm it's you" -----------------------------------------------------------

@MainActor
public final class PhraseConfirmModel: ObservableObject {
    public enum Rung: Hashable { case phrase, passkey, apple, email }
    public enum EmailStep { case address, code }

    @Published public private(set) var rungs: [Rung] = []
    @Published public private(set) var loaded = false
    /// The anchors listing didn't load — the step offers Try again rather
    /// than claiming the account has no way to confirm.
    @Published public private(set) var loadFailed = false
    @Published public private(set) var busy: Rung?
    @Published public var status: String?
    @Published public var phraseOpen = false
    @Published public var emailStep: EmailStep?

    let doors: PhraseConfirmDoors
    var onConfirmed: () -> Void = {}
    private var appleNonce: String?

    public init(doors: PhraseConfirmDoors) {
        self.doors = doors
    }

    /// Offer the doors this account actually has (its anchors listing, plus
    /// the vault's phrase wrap) that this platform can run.
    func load() async {
        guard let token = HomeSessionStore.load()?.token else { loaded = true; return }
        loadFailed = false
        loaded = false
        guard let anchors = try? await HomeClient().anchors(token: token) else {
            rungs = []
            loadFailed = true
            loaded = true
            return
        }
        let kinds = Set(anchors.map(\.kind))
        // Home lists the phrase as an anchor (anchors.go) — its truth decides.
        let hasPhrase = kinds.contains("phrase")
        var r: [Rung] = []
        if #available(iOS 18.0, macOS 15.0, *), doors.passkeyAnchor != nil, kinds.contains("passkey") { r.append(.passkey) }
        if kinds.contains("siwa") {
            if case .none = doors.apple {} else { r.append(.apple) }
        }
        if kinds.contains("email") { r.append(.email) }
        if hasPhrase { r.append(.phrase) }
        rungs = r
        // The one rung is the phrase: straight to its field (home.js).
        if r == [.phrase] { phraseOpen = true }
        if r == [.email] { emailStep = .address }
        loaded = true
    }

    private func confirmed(_ proof: String?) {
        guard let proof, !proof.isEmpty else {
            status = "That didn’t confirm it — try again."
            return
        }
        HomeCeremonyProof.note(proof)
        status = nil
        onConfirmed()
    }

    // The phrase: a fresh phrase login, keeping only its proof.
    func confirmPhrase(_ canonical: String) async throws {
        let keys = try await HomeSync.derivePhrase(canonical)
        let fin = try await HomeClient().phraseLogin(keys)
        confirmed(fin.proof)
    }

    func confirmPasskey() async {
        guard #available(iOS 18.0, macOS 15.0, *), let anchor = doors.passkeyAnchor?() else { return }
        busy = .passkey
        defer { busy = nil }
        do {
            let r = try await HomeAuth(anchor: anchor).signIn()
            confirmed(r.proof)
        } catch HomeAuthError.signedInWithoutPRF(_, let proof) {
            confirmed(proof) // it can't unlock, but it did prove it's you
        } catch let e as ASAuthorizationError where e.code == .canceled {
            // Backing out of the sheet is a choice, not an error.
        } catch {
            status = "That didn’t confirm it — try again."
        }
    }

    func prepareApple(_ request: ASAuthorizationAppleIDRequest) {
        let nonce = HomeAnchorAuth.mintNonce()
        appleNonce = nonce
        request.nonce = nonce
        busy = .apple
    }

    func finishApple(_ result: Result<ASAuthorization, Error>) async {
        let nonce = appleNonce
        appleNonce = nil
        defer { busy = nil }
        guard case .success(let auth) = result else { return } // a cancel is a choice
        guard let nonce, let cred = auth.credential as? ASAuthorizationAppleIDCredential,
              let idToken = HomeAnchorAuth.identityToken(from: cred) else {
            status = "Apple didn't return a usable sign-in — try again."
            return
        }
        await verifyApple(idToken, nonce: nonce)
    }

    func confirmAppleWeb() async {
        guard case .web(let run) = doors.apple else { return }
        busy = .apple
        defer { busy = nil }
        do {
            await verifyApple(try await run(), nonce: "")
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            // Closing Apple's window is a choice.
        } catch {
            status = "Apple didn't return a usable sign-in — try again."
        }
    }

    private func verifyApple(_ idToken: String, nonce: String) async {
        do {
            confirmed(try await HomeClient().siwaVerify(identityToken: idToken, nonce: nonce).proof)
        } catch {
            status = Self.serverLine(error)
        }
    }

    func requestEmail(_ email: String) async {
        busy = .email
        defer { busy = nil }
        do {
            try await HomeClient().emailRequest(email: email)
            emailStep = .code
            status = nil
        } catch {
            status = Self.serverLine(error)
        }
    }

    func verifyEmail(_ email: String, code: String) async {
        busy = .email
        defer { busy = nil }
        do {
            confirmed(try await HomeClient().emailVerify(email: email, code: code).proof)
        } catch {
            status = Self.serverLine(error)
        }
    }

    static func serverLine(_ error: Error) -> String {
        if case HomeClientError.http(_, let body) = error {
            let t = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, t.count <= 120 { return t }
        }
        return "Couldn't reach Eleven. Check your connection and try again."
    }
}

public struct PhraseConfirmView: View {
    @ObservedObject var model: PhraseConfirmModel
    /// Why the step is here again (a lapsed proof) — shown first.
    let note: String?
    @State private var email = ""
    @State private var code = ""

    public init(model: PhraseConfirmModel, note: String? = nil) {
        self.model = model
        self.note = note
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Confirm it’s you")
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(why)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note { PhraseStatusLine(kind: .error, text: note) }
            if !model.loaded {
                ProgressView().frame(maxWidth: .infinity)
            } else if model.loadFailed {
                PhraseStatusLine(kind: .error, text: "Couldn't load your sign-in options — try again.")
                Button {
                    Task { await model.load() }
                } label: {
                    Text("Try again").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else if model.phraseOpen {
                PhraseEntryView(showsHeading: false, submitTitle: PhraseCopy.t("signin.submit")) { canonical in
                    try await model.confirmPhrase(canonical)
                }
                if model.rungs.count > 1 {
                    Button("Back") { model.phraseOpen = false }
                        .controlSize(.large)
                }
            } else if let step = model.emailStep {
                emailForm(step)
            } else if model.rungs.isEmpty {
                // The host comes from HomeBase, so a dev/overridden home names itself.
                Text("Open Ways to unlock on \(HomeBase.url.host ?? HomeBase.url.absoluteString) to do this from a browser where you can sign in.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.rungs, id: \.self) { rung in rungButton(rung) }
            }
            if let s = model.status, !model.phraseOpen {
                PhraseStatusLine(kind: .error, text: s)
            }
        }
        .task { if !model.loaded { await model.load() } }
    }

    /// home.js openMethodsConfirmStep's lead line: "with any of these" once
    /// there's a choice of rungs on screen.
    private var why: String {
        model.loaded && !model.loadFailed && model.rungs.count > 1 && !model.phraseOpen && model.emailStep == nil
            ? "Changing your sign-in options needs a quick check — confirm it's you with any of these and you'll carry straight on."
            : "Changing your sign-in options needs a quick check — confirm it's you and you'll carry straight on."
    }

    @ViewBuilder private func rungButton(_ rung: PhraseConfirmModel.Rung) -> some View {
        switch rung {
        case .phrase:
            wide(PhraseCopy.t("door.phrase"), icon: "character.textbox", busy: false) { model.phraseOpen = true }
        case .passkey:
            wide("Confirm with your passkey", icon: "person.badge.key", busy: model.busy == .passkey) {
                Task { await model.confirmPasskey() }
            }
        case .email:
            wide("Email me a code", icon: "envelope", busy: false) { model.emailStep = .address }
        case .apple:
            switch model.doors.apple {
            case .native:
                #if os(iOS)
                SignInWithAppleButton(.continue) { model.prepareApple($0) } onCompletion: { result in
                    Task { await model.finishApple(result) }
                }
                .frame(height: 50)
                .disabled(model.busy != nil)
                .accessibilityLabel("Confirm with Apple")
                #else
                EmptyView()
                #endif
            case .web:
                wide("Confirm with Apple", icon: "apple.logo", busy: model.busy == .apple) {
                    Task { await model.confirmAppleWeb() }
                }
            case .none:
                EmptyView()
            }
        }
    }

    private func wide(_ title: String, icon: String, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: icon).accessibilityHidden(true) }
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(model.busy != nil)
    }

    @ViewBuilder private func emailForm(_ step: PhraseConfirmModel.EmailStep) -> some View {
        let addr = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if step == .address {
            Text("Enter the email address you sign in with and we'll send a code.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("you@example.com", text: $email)
                .textContentType(.emailAddress)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                #endif
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .accessibilityLabel("Your email address")
            Button {
                Task { await model.requestEmail(addr) }
            } label: {
                Text("Send code").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy != nil || !addr.contains("@"))
        } else {
            Text("Check your email for a 6-digit code.")
                .foregroundStyle(.secondary)
            TextField("6-digit code", text: $code)
                .textContentType(.oneTimeCode)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .font(.title3.monospacedDigit())
                .onChange(of: code) { _, v in
                    let digits = String(v.filter(\.isNumber).prefix(6))
                    if digits != v { code = digits }
                }
                .accessibilityLabel("The 6-digit code from your email")
            Button {
                Task { await model.verifyEmail(addr, code: code) }
            } label: {
                Text("Confirm").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy != nil || code.count != 6)
        }
        if model.rungs.count > 1 {
            Button("Back") {
                model.emailStep = nil
                code = ""
            }
            .controlSize(.large)
        }
    }
}

// ---- Add / Replace / Make a phrase ----------------------------------------------------

/// The make-a-phrase sheet's whole life: confirm first when the proof pocket
/// can't cover making one (≥3 minutes), then the card; a lapsed or
/// wrong-account proof at save time drops back to the confirm step with the
/// card kept exactly as it was.
public struct PhraseMakeSheet: View {
    public enum Mode {
        case make, add, replace
        /// Start fresh (StartFresh.swift): the phrase opens a new list that
        /// replaces the locked one, keeping this device's own spaces.
        case fresh([SavedInstance])
    }
    let mode: Mode
    let doors: PhraseConfirmDoors
    let onFinished: (Bool) -> Void

    @StateObject private var card = PhraseCardModel()
    @StateObject private var confirm: PhraseConfirmModel
    @State private var confirming = HomeCeremonyProof.fresh(minimum: HomeCeremonyProof.minimumForMaking) == nil
    @State private var confirmNote: String?

    public init(mode: Mode, doors: PhraseConfirmDoors, onFinished: @escaping (Bool) -> Void) {
        self.mode = mode
        self.doors = doors
        self.onFinished = onFinished
        _confirm = StateObject(wrappedValue: PhraseConfirmModel(doors: doors))
    }

    private var replacing: Bool { if case .replace = mode { true } else { false } }
    private var title: String {
        switch mode {
        case .make, .fresh: return PhraseCopy.t("make")
        case .add: return PhraseCopy.t("manage.add")
        case .replace: return PhraseCopy.t("manage.replace")
        }
    }

    public var body: some View {
        #if os(iOS)
        NavigationStack {
            ScrollView {
                content.padding(20)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if card.step != .done { Button(PhraseCopy.t("card.cancel")) { onFinished(false) } }
                }
            }
        }
        .interactiveDismissDisabled(card.saving)
        .onDisappear(perform: wipe)
        #else
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                content.padding(24)
            }
            if confirming {
                HStack {
                    Spacer()
                    Button(PhraseCopy.t("card.cancel")) { onFinished(false) }
                        .controlSize(.large)
                        .keyboardShortcut(.cancelAction)
                }
                .padding([.horizontal, .bottom], 24)
            }
        }
        .frame(width: 520)
        .frame(minHeight: 520, idealHeight: 640)
        .onDisappear(perform: wipe)
        #endif
    }

    /// Finished or dismissed: the phrase doesn't outlive the sheet in memory
    /// (the card model can, briefly, while SwiftUI tears the sheet down).
    private func wipe() {
        card.wipe()
        confirm.onConfirmed = {}
    }

    @ViewBuilder private var content: some View {
        if confirming {
            PhraseConfirmView(model: confirm, note: confirmNote)
                .onAppear {
                    // The confirm model (owned here) holds this closure, so it
                    // captures the two bindings, never the sheet — and it's
                    // cleared on the way out, so neither keeps the other alive.
                    let note = $confirmNote, step = $confirming
                    confirm.onConfirmed = {
                        note.wrappedValue = nil
                        step.wrappedValue = false
                    }
                }
                .onDisappear { confirm.onConfirmed = {} }
        } else {
            PhraseCardView(model: card, replacing: replacing, onSave: save,
                           onCancel: { onFinished(false) },
                           onDone: { onFinished(true) })
                // The save step's username needs the account's tag — read
                // while the person picks words, long before they get there.
                .task { await fillTag() }
        }
    }

    private func save(_ canonical: String) async throws {
        guard let proof = HomeCeremonyProof.fresh() else {
            backToConfirm(PhraseError.confirm.saveMessage)
            throw PhraseError.confirm
        }
        await fillTag()
        let keys = try await HomeSync.derivePhrase(canonical)
        do {
            if case .fresh(let instances) = mode {
                try await HomeSync.startFresh(keys, tag: card.accountTag, proof: proof, instances: instances)
            } else {
                try await HomeSync.registerPhrase(keys, proof: proof, tag: card.accountTag)
            }
        } catch let e as PhraseError where e == .confirm || e == .wrongAccount {
            HomeCeremonyProof.drop()
            backToConfirm(e.saveMessage)
            throw e
        }
    }

    /// The account's own tag, or a new one for a new list.
    private func fillTag() async {
        guard card.accountTag.isEmpty else { return }
        if case .fresh = mode { card.accountTag = Phrase.newAccountTag() } else {
            card.accountTag = await HomeSync.phraseAccountTag()
        }
    }

    private func backToConfirm(_ note: String) {
        confirmNote = note
        confirm.phraseOpen = confirm.rungs == [.phrase]
        confirming = true
    }
}

// ---- Ways to unlock ----------------------------------------------------------------------

/// The account menu's "Ways to unlock" — every way the saved spaces open:
/// this account's devices (each with its own wrap), keys in a password
/// manager (each marked "Opens your spaces" or "Signs you in, but can't
/// unlock" — words and an icon), and the phrase. Removing another device
/// makes it stick (HomeSync.removeDevice); removing THIS one is signing out,
/// which the host owns.
public struct WaysToUnlockView: View {
    @ObservedObject var model: HomeDevicesModel
    let deviceNoun: String
    let doors: PhraseConfirmDoors
    let onSignOutHere: () -> Void
    @State private var confirming: HomeDeviceRemoval.Row?
    @State private var making: PhraseMakeSheet.Mode?
    /// 🤖 The saved key being fixed, and how that ended: what comes next waits
    /// for the sheet to go, since two can't be up at once.
    @State private var fixing: HomeSync.PasswordManagerKey?
    @State private var fixed: (id: String, result: KeyFixView.Result)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var removingPhrase = false
    @State private var confirmForRemove = false
    @StateObject private var removeConfirm: PhraseConfirmModel

    public init(model: HomeDevicesModel, deviceNoun: String = HomeDeviceKey.deviceNoun,
                doors: PhraseConfirmDoors, onSignOutHere: @escaping () -> Void) {
        self.model = model
        self.deviceNoun = deviceNoun
        self.doors = doors
        self.onSignOutHere = onSignOutHere
        _removeConfirm = StateObject(wrappedValue: PhraseConfirmModel(doors: doors))
    }

    public var body: some View {
        Form {
            Section {
                if model.loading && model.rows.isEmpty {
                    ProgressView().frame(maxWidth: .infinity)
                } else if model.rows.isEmpty {
                    Text("No devices keep a key to your spaces yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.rows) { rowView($0) }
                }
            } header: {
                VStack(alignment: .leading, spacing: 10) {
                    Text(PhraseCopy.t("manage.sub"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(PhraseCopy.t("manage.devices"))
                }
            } footer: {
                if let line = HomeDevicesModel.othersLine(model.others) { Text(line) }
            }

            if !model.passwordManager.isEmpty {
                Section {
                    ForEach(model.passwordManager) { keyRow($0) }
                    if let line = model.keyStatus { PhraseStatusLine(kind: .ok, text: line) }
                } header: {
                    Text(PhraseCopy.t("manage.pm"))
                }
            }

            Section(PhraseCopy.t("manage.phrase")) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(PhraseCopy.t("manage.phrase")).fontWeight(.semibold)
                    Text(phraseLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                if model.canMakePhrase {
                    Button(PhraseCopy.t(model.hasPhrase ? "manage.replace" : "manage.add")) {
                        making = model.hasPhrase ? .replace : .add
                    }
                    if model.hasPhrase {
                        // The last-key guard runs first: never ask "are you
                        // sure?" for a removal that can't happen.
                        Button("Remove", role: .destructive) { if model.phraseRemovable() { removingPhrase = true } }
                            .disabled(model.busyID != nil)
                            .accessibilityLabel("Remove your phrase")
                    }
                }
            }

            if let status = model.status {
                Section {
                    PhraseStatusLine(kind: model.statusIsError ? .error : .ok, text: status)
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.load() }
        .confirmationDialog(confirming.map { "Remove \($0.label)?" } ?? "",
                            isPresented: Binding(get: { confirming != nil },
                                                 set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible,
                            presenting: confirming) { row in
            Button("Remove", role: .destructive) { Task { await model.remove(row) } }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text(HomeRemoval.confirmMessage())
        }
        .confirmationDialog("Remove your phrase? It will stop signing you in and stop opening your spaces.",
                            isPresented: $removingPhrase, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { startRemovePhrase() }
            Button("Keep", role: .cancel) {}
        }
        .sheet(item: Binding(get: { making.map(MakeItem.init) }, set: { making = $0?.mode })) { item in
            PhraseMakeSheet(mode: item.mode, doors: doors) { saved in
                making = nil
                if saved { model.flash(PhraseCopy.t("save.done")) }
                Task { await model.load() }
            }
        }
        .sheet(item: $fixing, onDismiss: afterFix) { key in
            KeyFixView(credentialID: key.id, anchor: { doors.passkeyAnchor?() }, canMakePhrase: model.canMakePhrase) {
                fixed = (key.id, $0)
                fixing = nil
            }
        }
        .sheet(isPresented: $confirmForRemove, onDismiss: { removeConfirm.onConfirmed = {} }) {
            confirmSheet
        }
    }

    private struct MakeItem: Identifiable {
        let mode: PhraseMakeSheet.Mode
        var id: String { "\(mode)" }
    }

    /// 🤖 A saved key, and "Fix this" on one that only signs in: while the
    /// spaces are open here is the only time it can be (mockup 13).
    @ViewBuilder private func keyRow(_ key: HomeSync.PasswordManagerKey) -> some View {
        let words = VStack(alignment: .leading, spacing: 3) {
            Text(key.label).fontWeight(.semibold)
            Label(PhraseCopy.t(key.opens ? "manage.pm.opens" : "manage.pm.signsOnly"),
                  systemImage: key.opens ? "checkmark.circle.fill" : "info.circle")
                .font(.caption)
                .foregroundStyle(key.opens ? Color.green : Color.secondary)
        }
        .accessibilityElement(children: .combine)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        layout {
            words
            if !key.opens, model.canMakePhrase, SavedKey.canAsk {
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                Button {
                    model.clearKeyStatus()
                    fixing = key
                } label: {
                    Text(LockoutCopy.t("keyfix.button"))
                        #if os(iOS)
                        .foregroundStyle(ReadableColor.accentText)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                #if os(iOS)
                .buttonStyle(.borderless)
                #endif
                .accessibilityLabel(LockoutCopy.t("keyfix.button.label", ["name": key.label]))
            }
        }
        .padding(.vertical, 2)
    }

    private func afterFix() {
        guard let (id, result) = fixed else { return }
        fixed = nil
        switch result {
        case .notNow: return
        case .makePhrase:
            making = model.hasPhrase ? .replace : .make
            return
        case .opens: model.keyFixed(id)
        case .gone: break // taken off the account, and the list will say so
        }
        Task { await model.load() }
    }

    private var phraseLine: String {
        guard model.hasPhrase else { return PhraseCopy.t("manage.phrase.none") }
        guard model.phraseAdded > 0 else { return "Opens your spaces on any device." }
        let d = Date(timeIntervalSince1970: model.phraseAdded / 1000)
        let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        let date = sameYear ? d.formatted(.dateTime.day().month(.abbreviated))
            : d.formatted(.dateTime.day().month(.abbreviated).year())
        return PhraseCopy.t("manage.phrase.set", ["date": date])
    }

    private func startRemovePhrase() {
        // home.js startRemovePhrase: the last-key guard BEFORE the confirm
        // step, so nobody proves it's them for a removal that's refused.
        guard model.phraseRemovable() else { return }
        if let proof = HomeCeremonyProof.fresh() {
            Task { await model.removePhrase(proof: proof) }
        } else {
            // The closure is held by removeConfirm, which this view owns —
            // so it captures the devices model and the sheet's binding, never
            // the view (whose StateObject would close the loop), and the
            // sheet's onDismiss clears it anyway.
            let devices = model
            let sheet = $confirmForRemove
            removeConfirm.onConfirmed = {
                sheet.wrappedValue = false
                if let proof = HomeCeremonyProof.fresh() { Task { await devices.removePhrase(proof: proof) } }
            }
            confirmForRemove = true
        }
    }

    @ViewBuilder private var confirmSheet: some View {
        #if os(iOS)
        NavigationStack {
            ScrollView { PhraseConfirmView(model: removeConfirm).padding(20) }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(PhraseCopy.t("card.cancel")) { confirmForRemove = false }
                    }
                }
        }
        #else
        VStack(alignment: .trailing, spacing: 16) {
            PhraseConfirmView(model: removeConfirm)
            Button(PhraseCopy.t("card.cancel")) { confirmForRemove = false }
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 460)
        #endif
    }

    @ViewBuilder private func rowView(_ row: HomeDeviceRemoval.Row) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.label).fontWeight(.semibold)
                if let sub = subline(row) {
                    Text(sub).font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if model.busyID == row.id {
                ProgressView()
            } else if row.current {
                Button("Sign out", action: onSignOutHere)
                    .accessibilityLabel("Sign out of this \(deviceNoun)")
            } else {
                Button("Remove") { confirming = row }
                    .disabled(model.busyID != nil)
                    .accessibilityLabel("Remove \(row.label)")
            }
        }
        .padding(.vertical, 2)
    }

    private func subline(_ row: HomeDeviceRemoval.Row) -> String? {
        if row.current { return "This \(deviceNoun)" }
        guard row.added > 0 else { return nil }
        let d = Date(timeIntervalSince1970: row.added / 1000)
        return "Added " + d.formatted(date: .abbreviated, time: .omitted)
    }
}
