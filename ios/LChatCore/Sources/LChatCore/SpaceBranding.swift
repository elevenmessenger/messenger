import CryptoKit
import Foundation

// 🤖 Changing the space's name, description, photo and contact, in the clear or
// sealed (docs/no-plaintext.md): the native twin of web/static/sealedbranding.js.
// SealedBranding.swift is what every member opens them with; only an admin gets
// this far.
//
// Any admin can change them, seal them or unseal them, from anywhere. So nothing
// here trusts what was read earlier: every change starts from a fresh read, and
// says which blob it started from, which the server refuses if it's no longer
// the one it has (branding.go). A refused change starts again from what's there.
@MainActor
final class SpaceBranding {
    /// GET /api/group, as a member.
    struct Group: Decodable {
        var name: String?
        var description: String?
        var admin_name: String?
        var admin_email: String?
        var avatar: Bool?
        var avatar_at: Int?
        var avatar_alt: String?
        var sealed: Bool?
        var branding_blob: String?
        var branding_salt: String?
        var branding_key_sealed: String?
        var entitlement: String?
    }

    /// The words, by the names the sealed blob and the server both use.
    enum Word: String, CaseIterable { case name, description, admin_name, admin_email, avatar_alt }
    typealias Words = [Word: String]

    /// What's in force.
    struct Now {
        var group: Group
        var sealed: Bool { group.sealed == true }
        /// Sealed, and opened here. The whole blob, so what a later version of
        /// Eleven puts in it is still there after this one changes something.
        var opened: [String: Any]?
        var b = ""
        var key: GroupKey?

        subscript(_ w: Word) -> String {
            if sealed { return opened?[w.rawValue] as? String ?? "" }
            return switch w {
            case .name: group.name ?? ""
            case .description: group.description ?? ""
            case .admin_name: group.admin_name ?? ""
            case .admin_email: group.admin_email ?? ""
            case .avatar_alt: group.avatar_alt ?? ""
            }
        }
    }

    enum Answer: Equatable { case ok, invalid, failed, again }

    private let api: LChatAPI
    private let priv: String
    private var origin: String { api.baseURL.absoluteString }
    /// Working a key out takes a while, and it's asked for before every change.
    private var last: (b: String, salt: String, key: GroupKey)?

    init(api: LChatAPI, userPriv: String) { (self.api, self.priv) = (api, userPriv) }

    // MARK: reading

    /// Nil when the space couldn't be asked.
    func read() async -> Now? {
        guard let g = await api.adminRead("/api/group?token=" + LChatAPI.piece(api.token), Group.self).value else { return nil }
        guard g.sealed == true else {
            SealedBrandingResolver.clearCache(origin: origin)
            return Now(group: g)
        }
        // The copy on this device first. It's no use once somebody has unsealed
        // the space and sealed it again, which makes a new key.
        let kept = SealedBrandingResolver.kept(origin: origin)
        if let now = await open(g, with: kept) { return now }
        struct Copy: Decodable { let b: String }
        if let copy = try? await spaceKey()?.decryptJSON(Copy.self, blob: g.branding_key_sealed ?? ""), copy.b != kept,
           let now = await open(g, with: copy.b) {
            SealedBrandingResolver.keep(copy.b, origin: origin)
            return now
        }
        return Now(group: g)
    }

    private func open(_ g: Group, with b: String) async -> Now? {
        guard !b.isEmpty, let key = await key(b, g.branding_salt ?? ""), let plain = try? key.decryptData(blob: g.branding_blob ?? ""),
              let opened = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else { return nil }
        return Now(group: g, opened: opened, b: b, key: key)
    }

    private func key(_ b: String, _ salt: String) async -> GroupKey? {
        if let last, last.b == b, last.salt == salt { return last.key }
        let made = await Task.detached(priority: .userInitiated) { try? SealedBrandingCrypto.deriveKey(b: b, saltB64url: salt) }.value
        if let made { last = (b, salt, made) }
        return made
    }

    private func spaceKey() async -> GroupKey? {
        await api.spaceKeyNow(priv: priv).flatMap { try? GroupKey(rawKey: $0) }
    }

    /// The photo, or nil when it can't be opened.
    func photo(_ now: Now) async -> Data? {
        guard let (data, type) = await photoAsStored() else { return nil }
        guard type == Self.sealedType else { return data }
        return Data(base64urlEncoded: String(decoding: data, as: UTF8.self)).flatMap { try? now.key?.decryptBytes($0) }
    }

    private static let sealedType = "application/vnd.lchat.sealed"

    private func photoAsStored() async -> (Data, type: String)? {
        guard let url = URL(string: "/api/server-avatar", relativeTo: api.baseURL) else { return nil }
        // Not a copy kept from before it was changed or sealed.
        guard let (data, resp) = try? await api.session.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)),
              let http = resp as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else { return nil }
        return (data, http.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg")
    }

    // MARK: changing

    /// Runs a change on what's there now, again if somebody else's got in first.
    private func changing(_ change: (Now) async -> Answer) async -> Answer {
        for _ in 0..<4 {
            guard let now = await read() else { return .failed }
            let r = await change(now)
            if r != .again { return r }
        }
        return .failed
    }

    private func post(_ path: String, _ body: [String: Any]) async -> Answer { Self.answer(await api.adminSend(path, body).outcome) }

    private static func answer(_ r: AdminOutcome) -> Answer {
        switch r {
        case .ok: .ok
        case .refused: .again
        case .invalid: .invalid
        case .failed: .failed
        }
    }

    /// Changes some of the words, and leaves the rest as they are.
    func save(_ words: Words) async -> Answer {
        await changing { now in
            if now.sealed { return await self.reseal(now, words) }
            var r = Answer.ok
            let three: [Word] = [.name, .admin_name, .admin_email]
            if three.contains(where: { words[$0] != nil }) {
                // This one empties what it isn't sent.
                r = await self.post("/api/admin/group", Dictionary(uniqueKeysWithValues: three.map { ($0.rawValue, words[$0] ?? now[$0]) }))
            }
            if r == .ok, let description = words[.description] { r = await self.post("/api/group-description", ["description": description]) }
            if r == .ok, let alt = words[.avatar_alt] { r = await self.post("/api/admin/settings", ["avatar_alt": alt]) }
            return r
        }
    }

    private func reseal(_ now: Now, _ words: Words, photo: Data? = nil) async -> Answer {
        guard var opened = now.opened, let key = now.key, let space = await spaceKey() else { return .failed }
        for (word, value) in words { opened[word.rawValue] = value }
        if photo != nil { opened["avatar_mime"] = "image/jpeg" }
        return await seal(opened, was: now.group.branding_blob ?? "", b: now.b, salt: now.group.branding_salt ?? "", key: key, space: space, photo: photo)
    }

    private func seal(_ words: [String: Any], was: String, b: String, salt: String, key: GroupKey, space: GroupKey, photo: Data?) async -> Answer {
        guard let plain = try? JSONSerialization.data(withJSONObject: words), let blob = try? key.encryptData(plain),
              let copy = try? space.encryptJSON(["b": b]) else { return .failed }
        var body = ["branding_was": was, "branding_blob": blob, "branding_salt": salt, "branding_key_sealed": copy]
        if let photo {
            guard let locked = try? key.encryptBytes(photo) else { return .failed }
            body["avatar_sealed"] = locked.base64urlEncodedString()
        }
        return await post("/api/admin/branding/seal", body)
    }

    /// A new photo, a JPEG, and what's in it.
    func save(photo: Data, alt: String) async -> Answer {
        await changing { now in
            if now.sealed { return await self.reseal(now, [.avatar_alt: alt], photo: photo) }
            return Self.answer(await self.api.adminUpload("/api/admin/server-avatar?alt=" + LChatAPI.piece(alt), photo))
        }
    }

    func removePhoto() async -> Answer {
        guard await api.adminSend("/api/admin/server-avatar", nil, method: "DELETE").outcome == .ok else { return .failed }
        // The server empties its description; a sealed one is ours to empty.
        _ = await changing { $0.sealed && !$0[.avatar_alt].isEmpty ? await self.reseal($0, [.avatar_alt: ""]) : .ok }
        return .ok
    }

    /// Makes a new key and locks what's there under it. The server clears
    /// everything readable in the same request.
    func seal() async -> Answer {
        await changing { now in
            if now.sealed { return .ok } // somebody else just did
            guard let space = await self.spaceKey() else { return .failed }
            let b = SealedBrandingCrypto.newB()
            let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.base64urlEncodedString()
            guard let key = await self.key(b, salt) else { return .failed }
            var words: [String: Any] = Dictionary(uniqueKeysWithValues: Word.allCases.map { ($0.rawValue, now[$0]) })
            words["avatar_mime"] = ""
            var photo: Data?
            if now.group.avatar == true {
                // The server drops a readable photo it gets no sealed one for,
                // so without this one nothing is written.
                guard let (data, type) = await self.photoAsStored() else { return .failed }
                photo = data
                words["avatar_mime"] = type
            }
            let r = await self.seal(words, was: "", b: b, salt: salt, key: key, space: space, photo: photo)
            if r == .ok { SealedBrandingResolver.keep(b, origin: self.origin) }
            return r
        }
    }

    /// Hands the server the words it can't read for itself. A sealed photo is no
    /// use to it, and is dropped: the admin adds it again.
    func unseal() async -> Answer {
        await changing { now in
            if !now.sealed { return .ok } // somebody else just did
            guard now.opened != nil else { return .failed }
            var body = Dictionary(uniqueKeysWithValues: Word.allCases.map { ($0.rawValue, now[$0]) })
            body["branding_was"] = now.group.branding_blob ?? ""
            let r = await self.post("/api/admin/branding/unseal", body)
            if r == .ok { SealedBrandingResolver.clearCache(origin: self.origin) }
            return r
        }
    }

    /// The space has a new key: the copy everyone opens the name with is put
    /// under it. This device's own copy is what makes that possible.
    func underNewKey() async {
        _ = await changing { $0.sealed ? await self.reseal($0, [:]) : .ok }
    }
}

extension LChatAPI {
    /// The space's key as it is now. An admin may have started a new one since
    /// this device read its own copy, and the old one is no use to anybody it's
    /// handed to: they'd keep it, and never be given the right one.
    func spaceKeyNow(priv: String) async -> Data? {
        guard let wrapped = await instanceKeyWrapped() else { return nil }
        return await Task.detached(priority: .userInitiated) { try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: priv) }.value
    }
}
