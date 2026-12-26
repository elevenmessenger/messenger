import Foundation

// 🤖 What Admin's Name and photo and Server pages are drawn from, and what they
// change. The words are the web's (AdminSpaceWords.swift); locking the name and
// photo is in SpaceBranding.swift.

/// The space itself, as an admin sees it.
struct AdminSpace: Equatable {
    /// GET /api/admin/settings, the part about updates.
    struct Update: Decodable, Equatable {
        var build: String?
        var semver: String?
        var checked_at: Int?
        var available_version: String?
        var available_semver: String?
        var major_held: Bool?
    }
    struct Settings: Decodable, Equatable {
        var update_auto: Bool?
        var update_download: Bool?
        var update_pin: String?
        var update_major: String?
        var update: Update?
        // What members can use and make. One the server doesn't say is as it
        // is on a new space.
        var ai_enabled: Bool?
        var apps_enabled: Bool?
        var bots_enabled: Bool?
        var member_apps_enabled: Bool?
        var space_installs_admins: Bool?
        var ai_models: AdminModels?
    }

    var words: SpaceBranding.Words = [:]
    var sealed = false
    var hasPhoto = false
    var photoAt = 0
    /// Eleven runs its server.
    var hosted = false
    var settings = Settings()
    var update: Update { settings.update ?? Update() }

    init(_ now: SpaceBranding.Now, _ settings: Settings) {
        // Sealed and not opened here, there's no name to show: the server's is a stand-in.
        words = Dictionary(uniqueKeysWithValues: SpaceBranding.Word.allCases.map { ($0, now[$0]) })
        sealed = now.sealed
        hasPhoto = now.group.avatar ?? false
        photoAt = now.group.avatar_at ?? 0
        hosted = !(now.group.entitlement ?? "").isEmpty
        self.settings = settings
    }
}

/// The space's photo: not read yet (or it can't be opened here), none, or this.
public enum AdminPhoto: Equatable { case unread, absent, there(Data) }

/// What's in the fields, kept when they look at another page.
struct AdminSpaceDraft: Equatable {
    static let fields: [SpaceBranding.Word] = [.name, .description, .admin_name, .admin_email]
    private(set) var written: SpaceBranding.Words = [:]
    /// What each had in it when it was last filled in. One that's different has
    /// been written in, so it's saved, and never filled in again.
    private var was: SpaceBranding.Words = [:]

    subscript(_ f: SpaceBranding.Word) -> String {
        get { written[f] ?? "" }
        set { written[f] = Self.cut(newValue, f) }
    }

    private static func trimmed(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    /// What has been written since.
    var changes: SpaceBranding.Words {
        Dictionary(uniqueKeysWithValues: Self.fields.map { ($0, Self.trimmed(written[$0])) }.filter { $0.1 != Self.trimmed(was[$0.0]) })
    }
    mutating func fill(_ got: SpaceBranding.Words) {
        let mine = changes
        for f in Self.fields where mine[f] == nil { (written[f], was[f]) = (got[f] ?? "", got[f] ?? "") }
    }
    mutating func saved(_ some: SpaceBranding.Words) { was.merge(some) { _, new in new } }

    /// No more than the space takes. An emoji isn't cut in half.
    static func cut(_ s: String, _ f: SpaceBranding.Word) -> String {
        var s = s
        switch f {
        case .name, .admin_name: while s.unicodeScalars.count > 60 { s.removeLast() }
        case .description: while s.utf16.count > 500 { s.removeLast() }
        case .admin_email: while s.utf16.count > 120 { s.removeLast() }
        case .avatar_alt: while s.utf8.count > 300 { s.removeLast() }
        }
        return s
    }
}

extension AdminModel {
    /// Reads it again. A reading that fails leaves what's there, and one that set
    /// off before a change doesn't count.
    func loadSpace() async {
        guard let api, let branding else { spaceFailed = true; return }
        spaceTurn += 1
        let mine = spaceTurn
        async let named = branding.read()
        async let set = api.adminRead("/api/admin/settings", AdminSpace.Settings.self).value
        let (now, settings) = await (named, set)
        guard mine == spaceTurn else { return }
        guard let now, let settings else { spaceFailed = true; return }
        spaceFailed = false
        let got = AdminSpace(now, settings)
        if got != space { space = got }
        if !savingSpace { draft.fill(got.words) }

        guard got.hasPhoto else { (photo, photoShown) = (.absent, ""); return }
        let which = "\(got.photoAt) \(got.sealed)"
        guard which != photoShown else { return }
        let bytes = await branding.photo(now)
        guard mine == spaceTurn, let bytes else { return } // tried again the next time
        (photo, photoShown) = (.there(bytes), which)
    }

    /// A change that worked is shown at once.
    private func put(_ change: (inout AdminSpace) -> Void) async {
        spaceTurn += 1
        if var s = space { change(&s); space = s }
        await loadSpace()
    }

    private func said(_ r: SpaceBranding.Answer?, _ done: String) -> String {
        switch r {
        case .ok: done
        case .invalid: AdminSpaceWords.invalid
        default: AdminWords.failed
        }
    }

    // MARK: name and photo. Each hands back the line to say.

    func saveSpace() async -> String {
        let some = draft.changes
        guard AdminSpaceWords.valid(name: some[.name], contact: some[.admin_name], email: some[.admin_email]) else { return AdminSpaceWords.invalid }
        guard !some.isEmpty else { return AdminSpaceWords.saved }
        savingSpace = true
        let r = await branding?.save(some)
        savingSpace = false
        guard r == .ok else { return said(r, "") }
        draft.saved(some)
        if let name = some[.name] { store.called(name, sealed: space?.sealed ?? false) }
        await put { $0.words.merge(some) { _, new in new } }
        return AdminSpaceWords.saved
    }

    func describePhoto(_ words: String) async -> String {
        let alt = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = await branding?.save([.avatar_alt: alt])
        if r == .ok { await put { $0.words[.avatar_alt] = alt } }
        return said(r, AdminSpaceWords.saved)
    }

    /// Any picture: it's made smaller, and where it was taken is left out.
    func savePhoto(_ picture: Data?) async -> String {
        guard let picture, let jpeg = await Task.detached(priority: .userInitiated, operation: { processImage(picture, maxDim: 400)?.bytes }).value
        else { return AdminWords.failed }
        // The description goes with the photo, or a new one would lose it.
        let r = await branding?.save(photo: jpeg, alt: space?.words[.avatar_alt] ?? "")
        guard r == .ok else { return AdminWords.failed }
        (photo, photoShown) = (.there(jpeg), "")
        await put { $0.hasPhoto = true }
        return AdminSpaceWords.photoSaved
    }

    func removePhoto() async -> String {
        guard await branding?.removePhoto() == .ok else { return AdminSpaceWords.photoStays }
        photo = .absent
        await put { ($0.hasPhoto, $0.words[.avatar_alt]) = (false, "") }
        return AdminSpaceWords.photoRemoved
    }

    func setSealed(_ on: Bool) async -> String {
        guard await (on ? branding?.seal() : branding?.unseal()) == .ok else { return AdminWords.failed }
        if let name = space?.words[.name] { store.called(name, sealed: on) }
        if !on { photo = .absent }
        await put {
            $0.sealed = on
            if !on { $0.hasPhoto = false } // undoing it can't bring the photo back
        }
        return on ? AdminSpaceWords.sealed : AdminSpaceWords.unsealed
    }

    // MARK: server

    func setUpdates(_ body: [String: Any], _ change: (inout AdminSpace.Settings) -> Void) async -> String {
        guard await api?.adminChange("/api/admin/settings", body) == .ok else { return AdminWords.failed }
        await put { change(&$0.settings) }
        return ""
    }

    func testNotification() async -> String {
        struct Sent: Decodable { let sent: Int }
        guard let r = await api?.adminSend("/api/admin/test-push", nil), r.outcome == .ok,
              let n = r.reply.flatMap({ try? JSONDecoder().decode(Sent.self, from: $0) })?.sent else { return AdminSpaceWords.testFailed }
        return AdminSpaceWords.tested(n)
    }

    /// The space forgets its key. On the web the next person to open it makes
    /// the new one, but an app only does that for a space it has just made, so
    /// where everybody uses an app nobody would. This one makes it now.
    func startWithNewKey() async -> String {
        guard let api, await api.adminChange("/api/admin/instance-key/reset", [:]) == .ok else { return AdminWords.failed }
        let now = await api.instanceKeyStatus()
        var made = now.map { $0.wrapped != nil || !$0.have.isEmpty } ?? false // by somebody else, just now
        if now != nil, !made {
            let raw = ECIES.randomAESKey(), me = store.instance
            let called = person(store.myUserId)?.label ?? ""
            if let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: me.userPub),
               await api.grantInstanceKey([["user_id": store.myUserId, "wrapped": wrapped]]) {
                made = true
                let name = called.isEmpty ? me.screenName : called
                if !name.isEmpty, let mine = try? GroupKey(rawKey: raw).encryptJSON(name) { await api.postLabel(labelBlob: mine) }
                await branding?.underNewKey()
            }
        }
        await store.refresh()
        await load()
        return made ? AdminSpaceWords.fixMade : AdminSpaceWords.fixDone
    }
}

extension ThreadStore {
    /// The space has just been given this name, or sealed or unsealed with it. A
    /// sealed one is only opened once, so it has to be told.
    func called(_ name: String, sealed: Bool) {
        sealedInstanceName = sealed && !name.isEmpty ? name : nil
        if !name.isEmpty { instanceName = name }
    }
}
