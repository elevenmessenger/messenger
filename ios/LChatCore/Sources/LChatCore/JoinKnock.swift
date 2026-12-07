import Foundation

// 🤖 Open join links, natively (docs/open-join-links.md, slice 3) — the twin
// of the web's knock.js + joinknock.js, shared by the iOS and Mac sheets.
//
// A reusable link (`<origin>/ask#l=<L>~<b>`) grants the right to ASK, never a
// key. The joiner makes a keypair on this device, seals their name and note to
// each admin's public key, and knocks; the server stores blobs it can't open.
// When an admin approves (or an "anyone with the link" link lets them straight
// in), the pending token this device already holds becomes its device token,
// and the space key reaches it like any new member's: through the keyless
// nudge an online holder answers.
//
// The pending request is parked in the Keychain (it holds the private key), so
// closing the sheet or the app resumes the wait instead of knocking again with
// a fresh keypair: reopening the link picks it up, and so does the app coming
// back to the foreground (JoinKnock.resumeApproved).

/// A parsed open join link. `brandingKey` is the sealed-branding key some
/// spaces' links carry; the native sheets read the public branding instead,
/// like every other invite, so it is kept only for completeness.
public struct AskLink: Equatable {
    public let origin: String
    public let linkID: String
    public let brandingKey: String
}

private func matches(_ s: String, _ pattern: String) -> Bool {
    s.range(of: pattern, options: .regularExpression) != nil
}

/// Validate an open join link and reduce it to its parts, or nil when it
/// isn't one. Pinned to knock.js parseJoinLinkFragment's rules.
public func parseAskLink(_ raw: String) -> AskLink? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let c = URLComponents(string: trimmed),
          let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = c.host?.lowercased(), !host.isEmpty,
          c.user == nil, c.password == nil,
          c.path == "/ask" || c.path == "/ask/",
          let frag = c.percentEncodedFragment, frag.hasPrefix("l=")
    else { return nil }
    let parts = frag.dropFirst(2).split(separator: "~", maxSplits: 1, omittingEmptySubsequences: false)
    let linkID = parts.first.map(String.init) ?? ""
    guard matches(linkID, "^[A-Za-z0-9_-]{16,128}$") else { return nil }
    let b = parts.count > 1 ? String(parts[1]) : ""
    var o = URLComponents()
    o.scheme = scheme
    o.host = host
    o.port = c.port
    guard let origin = o.url?.absoluteString else { return nil }
    return AskLink(origin: origin, linkID: linkID,
                   brandingKey: matches(b, "^[a-z2-7]{8,32}$") ? b : "")
}

/// The space either kind of link leads to: a one-time invite or an open
/// join link.
public func linkOrigin(_ link: String) -> String? {
    parseJoinLink(link)?.origin ?? parseAskLink(link)?.origin
}

/// How a link lets people in right now: an admin decides (`ask`), straight in
/// (`auto`), or an instant link whose paid seats are taken, so an admin
/// decides after all (`full`).
public enum JoinKnockMode: Equatable {
    case ask, auto, full
}

/// A request this device has sent and is waiting on. Holds the joiner's
/// private key until approval moves it into a SavedInstance.
public struct PendingKnock: Codable, Equatable {
    public let origin: String
    public let linkID: String
    public let token: String
    public let pub: String
    public let priv: String
    public let name: String
    public let at: Double // seconds since 1970
}

/// What a status check found.
public enum KnockStatus: Equatable {
    case pending
    case approved(userId: String)
    case declined
    case expired
    case unreachable
}

public struct JoinKnockError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
    init(_ m: String) { message = m }
}

public enum JoinKnock {
    /// Matches the server's pending lifetime (joinPendingKeep): past it the
    /// request is gone, so the parked copy is too.
    static let ttl: Double = 30 * 24 * 60 * 60
    static let account = "lchat.pendingKnocks"

    /// How long to wait between status checks: brisk while the joiner is
    /// likely watching, then easing off (knock.js knockPollDelay).
    public static func pollDelay(elapsed: TimeInterval) -> TimeInterval {
        if elapsed < 2 * 60 { return 4 }
        if elapsed < 30 * 60 { return 15 }
        return 60
    }

    // ---- the parked requests -------------------------------------------------

    /// Drops requests past the server's lifetime. Pure, for the tests.
    static func live(_ all: [PendingKnock], now: Double) -> [PendingKnock] {
        all.filter { now - $0.at <= ttl }
    }

    @MainActor public static func parked() -> [PendingKnock] {
        live(Keychain.load([PendingKnock].self, account: account) ?? [], now: Date().timeIntervalSince1970)
    }

    /// The request in flight for this link, if this device sent one.
    @MainActor public static func parked(for link: AskLink) -> PendingKnock? {
        parked().first { $0.origin == link.origin && $0.linkID == link.linkID }
    }

    @MainActor static func park(_ p: PendingKnock) {
        var all = parked().filter { $0.token != p.token }
        all.append(p)
        Keychain.save(all, account: account)
    }

    /// Removes a parked request; true only for the caller that found it there,
    /// so a request is finished once even when the sheet and the foreground
    /// check see the approval together.
    @MainActor @discardableResult static func unpark(_ p: PendingKnock) -> Bool {
        let all = parked()
        guard all.contains(where: { $0.token == p.token }) else { return false }
        let rest = all.filter { $0.token != p.token }
        if rest.isEmpty { Keychain.clear(account: account) } else { Keychain.save(rest, account: account) }
        return true
    }

    // ---- the wire -------------------------------------------------------------

    public struct Info: Equatable {
        public let mode: JoinKnockMode
        public let admins: [Admin]
        public struct Admin: Equatable, Decodable {
            public let user_id: String
            public let public_key: String
        }
    }

    /// The link's first read: can it take a request, how will it be handled,
    /// and whose keys to seal the intro to. Throws the joiner-facing reason.
    public static func info(_ link: AskLink) async throws -> Info {
        struct Resp: Decodable {
            let ok: Bool?; let reason: String?; let approval: String?; let seats_full: Bool?
            let admins: [Info.Admin]?
        }
        guard let base = URL(string: link.origin) else { throw JoinKnockError(JoinKnockCopy.cantReach) }
        let r: Resp
        do {
            let (data, _) = try await URLSession.shared.data(from: base.appending(path: "/api/join-link/\(link.linkID)"))
            r = try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw JoinKnockError(JoinKnockCopy.cantReach)
        }
        guard r.ok == true, let admins = r.admins, !admins.isEmpty else {
            throw JoinKnockError(JoinKnockCopy.closed(reason: r.reason ?? "closed"))
        }
        let mode: JoinKnockMode = r.approval == "auto" ? .auto : (r.seats_full == true ? .full : .ask)
        return Info(mode: mode, admins: admins)
    }

    /// The intro each admin opens: name and note, sealed per admin on this
    /// device (joinknock.js sendKnock). Name and note are capped like the web.
    static func sealIntros(name: String, note: String, admins: [Info.Admin]) throws -> [[String: String]] {
        let intro: [String: Any] = ["v": 1, "name": String(name.prefix(32)), "note": String(note.prefix(280))]
        let bytes = try JSONSerialization.data(withJSONObject: intro)
        return try admins.map { ["admin_id": $0.user_id, "blob": try ECIES.seal(bytes: bytes, recipientPubB64: $0.public_key)] }
    }

    /// Asks to join (or, on an instant link, joins). Parks the request and
    /// returns it with whether it was let straight in.
    @MainActor
    public static func knock(_ link: AskLink, info: Info, name: String, note: String) async throws -> (PendingKnock, approvedUserId: String?) {
        guard let base = URL(string: link.origin) else { throw JoinKnockError(JoinKnockCopy.cantReach) }
        let kp = ECIES.generateUserKeypair()
        let blobs: [[String: String]]
        do {
            blobs = try sealIntros(name: name, note: info.mode == .auto ? "" : note, admins: info.admins)
        } catch {
            throw JoinKnockError(JoinKnockCopy.prepareFailed)
        }
        var req = URLRequest(url: base.appending(path: "/api/join-link/\(link.linkID)/knock"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["public_key": kp.pub, "blobs": blobs])
        struct Resp: Decodable { let token: String?; let status: String?; let user_id: String? }
        let data: Data, code: Int
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            data = d
            code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            throw JoinKnockError(JoinKnockCopy.cantReach)
        }
        if code == 429 { throw JoinKnockError(JoinKnockCopy.busy) }
        if code == 410 { throw JoinKnockError(JoinKnockCopy.closed(reason: "closed")) }
        guard code == 200, let r = try? JSONDecoder().decode(Resp.self, from: data),
              let token = r.token, !token.isEmpty else {
            throw JoinKnockError(JoinKnockCopy.didntGoThrough)
        }
        let p = PendingKnock(origin: link.origin, linkID: link.linkID, token: token,
                             pub: kp.pub, priv: kp.priv, name: name,
                             at: Date().timeIntervalSince1970)
        park(p)
        return (p, r.status == "approved" ? (r.user_id ?? "") : nil)
    }

    public static func status(_ p: PendingKnock) async -> KnockStatus {
        guard let base = URL(string: p.origin),
              var c = URLComponents(url: base.appending(path: "/api/join-request"), resolvingAgainstBaseURL: false)
        else { return .unreachable }
        c.queryItems = [URLQueryItem(name: "token", value: p.token)]
        guard let url = c.url else { return .unreachable }
        struct Resp: Decodable { let status: String?; let user_id: String? }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return .expired }
            guard code == 200, let r = try? JSONDecoder().decode(Resp.self, from: data) else { return .unreachable }
            switch r.status {
            case "approved": return .approved(userId: r.user_id ?? "")
            case "declined": return .declined
            default: return .pending
            }
        } catch {
            return .unreachable
        }
    }

    /// Stands the space up for this device once approved — the tail of
    /// SpaceClaim.claim for a member: the pending token is now the device
    /// token, the name waits to publish until the space key arrives, and
    /// Eleven's welcome opens without asking the name again. Nil when another
    /// caller already finished this request.
    @MainActor
    public static func finish(_ p: PendingKnock, userId: String) async -> SavedInstance? {
        guard unpark(p), let base = URL(string: p.origin) else { return nil }
        var inst = SavedInstance(origin: p.origin, deviceToken: p.token, screenName: p.name,
                                 userPub: p.pub, userPriv: p.priv)
        let api = LChatAPI(baseURL: base, token: p.token)
        inst.myUserId = userId
        if inst.myUserId.isEmpty {
            inst.myUserId = await api.roster().first(where: { $0.public_key == p.pub })?.user_id ?? ""
        }
        // No copy of the space key is wrapped to us yet: ask any online holder
        // now (an approving admin already sent one; on an instant link the
        // bot answers this). ThreadStore keeps nudging until it lands.
        if let status = await api.instanceKeyStatus(), status.wrapped == nil, !status.have.isEmpty {
            await api.nudgeInstanceKey()
        }
        // Published by ThreadStore under the space key once it arrives (a
        // label nobody can decrypt helps no one).
        if !p.name.isEmpty { PendingLabel.park(p.name, instanceID: inst.id) }
        if await SpaceSetup.createWelcomeThread(inst) {
            WelcomeLanding.markPending(inst, namedAtJoin: !p.name.isEmpty)
        }
        return inst
    }

    /// Checks every parked request (the app coming to the foreground) and
    /// finishes the approved ones; declined and expired ones are dropped.
    @MainActor
    public static func resumeApproved() async -> [SavedInstance] {
        var done: [SavedInstance] = []
        for p in parked() {
            switch await status(p) {
            case .approved(let uid):
                if let inst = await finish(p, userId: uid) { done.append(inst) }
            case .declined, .expired:
                unpark(p)
            case .pending, .unreachable:
                break
            }
        }
        return done
    }
}
