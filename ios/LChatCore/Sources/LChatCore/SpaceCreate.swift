import Foundation

// 🤖 Native "Create a new space": the pure fader math (a port of home's
// web/static/fader.js — home/test/fader.test.mjs pins the same values on the
// web side, FaderMathTests pins these) and the claim pipeline that turns the
// provisioner's setup link into a working SavedInstance without any webview.
//
// The claim mirrors web/static/join.js's setup-invite branch exactly: derive
// {id, wrapKey, claimSecret} from the fragment secret (the server never sees
// T), claim for a device token, generate a fresh identity keypair, register
// the pubkey — then, because we're the space's first member, bootstrap the
// instance key (mirroring shell.js setupInstanceKey's first-member branch)
// and publish our encrypted label under it. The server stores only blobs.

// ---- fader math (see fader.js — keep the constants in lockstep) ------------

public enum FaderPhase: Equatable {
    case idle, slide, snap, build, done
}

public enum FaderMath {
    /// 1..10 live in the first 86% of the slot; 11 sits past the gap.
    public static let runEnd = 0.86
    /// Continued pull at 10 before the snap to 11 (ms).
    public static let holdMS = 900.0
    /// The wild window between the snap and the building pane (ms).
    public static let snapMS = 950.0
    /// Base shake amplitude (points) at full level; multiplier at eleven.
    public static let shake = 1.7
    public static let cranked = 2.3

    /// Position → value: linear 1..10 across the run, clamped — eleven is
    /// never reachable by position, only by the hold.
    public static func value(fraction: Double) -> Double {
        1 + min(1, max(0, fraction / runEnd)) * 9
    }

    /// The scene's "loudness" (shake/dust/LED drive): silent below 5, ramping
    /// to 5/6 at 10, pinned PAST the scale (1.2) for the whole snap+build, and
    /// cut dead at done (silence before the confetti).
    public static func level(phase: FaderPhase, value: Double, pressure: Double) -> Double {
        if phase == .snap || phase == .build { return 1.2 }
        if phase == .done { return 0 }
        return max(0, (value - 5) / 6) + pressure * 0.25
    }
}

// ---- the claim pipeline -----------------------------------------------------

public struct SpaceClaimError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
    init(_ m: String) { message = m }
}

/// The whole native pipeline, run under "Building your space" and finished
/// BEFORE success is declared: provision via home, claim the setup link, and
/// apply the minimal setup — so quitting at the confetti can't strand a
/// half-born space, and setup_complete (the reaper's not-abandoned signal)
/// never rides on a fire-and-forget call after the fact.
public enum SpaceCreationFlow {
    public static func run(screenName: String) async throws -> SavedInstance {
        guard let session = HomeSessionStore.load() else {
            throw SpaceClaimError("Sign in first — your new space is saved into your account.")
        }
        let creation = try await HomeClient().createSpace(token: session.token)
        let inst = try await SpaceClaim.claim(setupLink: creation.setup_link,
                                              screenName: screenName)
        // Eleven's setup conversation is already standing (SpaceClaim creates
        // its thread and arms the landing for any admin-granting link), so
        // this is just the minimal server-side setup: name-less, and
        // setup_complete as the reaper's not-abandoned signal.
        await SpaceSetup.finish(origin: inst.origin, token: inst.deviceToken, name: "")
        return inst
    }
}

public enum SpaceClaim {
    static let cantReach = "Couldn't reach your new space — check your connection and try again."

    /// Claim any `/join/…#<T>` link natively and stand the space up for this
    /// device — all three invite shapes join.js handles, no webview:
    /// - setup / generic member invite (no wrapped payload): fresh keypair;
    /// - DM invite ({threadKey}): fresh keypair, the thread key re-wrapped to
    ///   it and sent with the claim (the server stores our copy);
    /// - add-device ({priv, pub}): the carried identity is adopted verbatim.
    /// Returns a ready-to-add SavedInstance (myUserId resolved when the roster
    /// already lists us; else on first thread-list load, like any instance).
    public static func claim(setupLink: String, screenName: String) async throws -> SavedInstance {
        guard let (origin, joinURL) = parseJoinLink(setupLink),
              let base = URL(string: origin),
              let t = inviteSecret(fromFragment: joinURL.fragment ?? ""),
              let derived = try? InviteCrypto.derive(t) else {
            throw SpaceClaimError("That link doesn't look right.")
        }

        // The invite must still be live (single-use; the server only ever sees
        // the derived id, never T). A network failure is a network failure —
        // never misreported as "expired" (the retry-able and the dead-end are
        // different problems).
        struct InviteInfo: Decodable { let ok: Bool?; let wrapped: String?; let grants_admin: Bool? }
        let info: InviteInfo
        do {
            info = try await getJSON(base.appending(path: "/api/key-invite/\(derived.id)"))
        } catch {
            throw SpaceClaimError(cantReach)
        }
        guard info.ok == true else {
            throw SpaceClaimError("This link has expired or was already used.")
        }

        // The wrapped payload (when present) decides the shape.
        // `name` is the hint a short link leaves out of its fragment
        // (docs/short-links.md); the fragment still wins when it has one.
        struct InvitePayload: Decodable { let priv: String?; let pub: String?; let pqPriv: String?; let threadKey: String?; let name: String? }
        var keypair: (pub: String, priv: String)
        var pqSeed: String? // add-device: the post-quantum seed, when the sender has one
        var wrappedSelf = "" // a DM invite's thread key, re-wrapped to us
        var suggested = ""   // add-device links carry the name in the fragment
        var addDevice = false // add-device re-registers an existing key: no new bind-MAC
        if let w = info.wrapped, !w.isEmpty {
            guard let payload = try? derived.wrapKey.decryptJSON(InvitePayload.self, blob: w) else {
                throw SpaceClaimError("Couldn't unlock this link (wrong or corrupt secret).")
            }
            if let priv = payload.priv, let pub = payload.pub {
                // Add-device: sign in as the existing identity.
                keypair = (pub, priv)
                pqSeed = payload.pqPriv
                addDevice = true
                suggested = suggestedName(fromFragment: joinURL.fragment ?? "")
                    ?? payload.name.map { String($0.prefix(64)) }.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "Me"
            } else if let tk = payload.threadKey, let raw = Data(base64urlEncoded: tk) {
                // DM invite: fresh identity, our copy of the DM key rides with
                // the claim (join.js wrapThreadKey(threadKey, kp.publicKey)).
                keypair = ECIES.generateUserKeypair()
                wrappedSelf = (try? ECIES.wrap(rawKey: raw, recipientPubB64: keypair.pub)) ?? ""
                guard !wrappedSelf.isEmpty else {
                    throw SpaceClaimError("Couldn't unlock this link (wrong or corrupt secret).")
                }
            } else {
                throw SpaceClaimError("Couldn't unlock this link (wrong or corrupt secret).")
            }
        } else {
            keypair = ECIES.generateUserKeypair()
        }

        // Claim: proof-of-possession is the derived claim secret.
        struct ClaimResp: Decodable { let ok: Bool?; let token: String? }
        let claim: ClaimResp
        do {
            claim = try await postJSON(
                base.appending(path: "/api/key-invite/\(derived.id)/claim"),
                body: ["wrapped": wrappedSelf, "claim_secret": derived.claimSecret])
        } catch {
            throw SpaceClaimError(cantReach)
        }
        guard claim.ok == true, let token = claim.token, !token.isEmpty else {
            throw SpaceClaimError("Couldn't claim this link — it may already be used.")
        }

        let screenName = screenName.isEmpty ? suggested : screenName
        let api = LChatAPI(baseURL: base, token: token)
        // Key transparency (#573): a fresh joiner MACs its key under the
        // T-derived bind key so the inviter can verify it wasn't substituted.
        // Add-device keeps its original binding (no new MAC).
        let bindMac = addDevice ? "" : (InviteCrypto.bindMac(bindKeyB64: derived.bindKey, pubB64: keypair.pub) ?? "")
        await api.ensurePubkey(keypair.pub, bindMac: bindMac)

        var inst = SavedInstance(origin: origin, deviceToken: token,
                                 screenName: screenName,
                                 userPub: keypair.pub, userPriv: keypair.priv, userPqPriv: pqSeed)
        // A roster read straight after registering the key can miss us; an
        // empty id would skip the welcome thread below for good (nothing
        // re-arms it — #1376's "no welcome, everyone is Someone"), so give
        // the roster a few short breaths first.
        for attempt in 0..<4 {
            inst.myUserId = await api.roster()
                .first(where: { $0.public_key == keypair.pub })?.user_id ?? ""
            if !inst.myUserId.isEmpty || attempt == 3 { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        // First member of a brand-new space: bootstrap the instance key
        // (shell.js setupInstanceKey's mint branch) so labels, profile photos
        // and native invites work without the space ever being opened on web.
        // Best-effort — a web visit heals a missing key via the nudge path —
        // but the label publishes ONLY once the grant verifiably landed:
        // a label under a key the server never kept decrypts for no one.
        if !inst.myUserId.isEmpty,
           let status = await api.instanceKeyStatus(),
           status.wrapped == nil {
            if status.have.isEmpty {
                let raw = ECIES.randomAESKey()
                if let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: keypair.pub),
                   await api.grantInstanceKey([["user_id": inst.myUserId, "wrapped": wrapped]]),
                   !screenName.isEmpty, let ik = try? GroupKey(rawKey: raw),
                   let blob = try? ik.encryptJSON(screenName) {
                    await api.postLabel(labelBlob: blob)
                }
            } else {
                // Joining an existing space: the key exists but no copy is
                // wrapped to us yet. Nudge any online holder right now (the
                // web's setupInstanceKey keyless branch); ThreadStore keeps
                // re-nudging on foreground + a slow timer until the grant
                // lands — a keyless member renders everyone as "Someone".
                await api.nudgeInstanceKey()
            }
        }

        // Eleven's opening conversation, whichever side of the invite this is.
        // Add-device is neither: an existing member's new device has already
        // met Eleven.
        //
        // ADMIN (a setup link): the space's first screen is the SETUP
        // conversation. Not only the natively-created space — a space created
        // on the web and handed over with "Open in the app" arrives here too,
        // and used to land its admin in a space with no threads at all: no
        // Eleven, no name asked, no way to the Admin app. The gate is the
        // web's own (shell.js maybeStartSetup): admin + setup not yet done,
        // so an admin-granting invite into an already-set-up space (a
        // co-admin) never resurfaces a finished conversation.
        //
        // MEMBER: the welcome conversation, where a fresh joiner is greeted
        // and asked their name — the native twin of join.js
        // markWelcomePending + shell.js maybeStartWelcome. Without it a
        // native joiner stays "Someone" to everyone (#1376).
        if !addDevice {
            if info.grants_admin == true {
                if await api.setupPending(), await SpaceSetup.createSetupThread(inst) {
                    await SetupLanding.markPending(inst)
                }
            } else if await SpaceSetup.createWelcomeThread(inst) {
                await WelcomeLanding.markPending(inst)
            }
        }
        return inst
    }

    /// 🤖 What an invite means when this device ALREADY holds an identity for
    /// its space (the onboarding review's P0-6): never a second member. A
    /// claim mints a fresh keypair, and saving it over the existing record
    /// would replace who you are here — on this device and, through the
    /// vault push, on every device. The web's join.js has the same three
    /// "adopt" answers; this is their native twin:
    /// - a DM invite ({threadKey}) joins that chat as you (POST …/adopt with
    ///   the DM key wrapped to your existing key) → `.openThread`;
    /// - a co-admin invite (grants_admin) promotes you → `.promoted`;
    /// - anything else (a plain member invite, an add-device link, a dead or
    ///   unreachable link) just opens the space you're in, and leaves a live
    ///   member invite unspent so it can be passed on → `.open`.
    public enum ExistingSpaceInvite: Equatable {
        case open
        case openThread(String)
        case promoted
    }

    public static func adopt(link: String, as existing: SavedInstance) async throws -> ExistingSpaceInvite {
        guard let (_, joinURL) = parseJoinLink(link),
              let base = URL(string: existing.origin),
              let t = inviteSecret(fromFragment: joinURL.fragment ?? ""),
              let derived = try? InviteCrypto.derive(t) else { return .open }
        struct InviteInfo: Decodable { let ok: Bool?; let wrapped: String?; let grants_admin: Bool? }
        guard let info: InviteInfo = try? await getJSON(base.appending(path: "/api/key-invite/\(derived.id)")),
              info.ok == true else { return .open }

        struct AdoptResp: Decodable { let ok: Bool?; let thread_id: String? }
        func adoptCall(wrapped: String) async throws -> AdoptResp {
            do {
                return try await postJSON(base.appending(path: "/api/key-invite/\(derived.id)/adopt"),
                                          body: ["token": existing.deviceToken, "wrapped": wrapped,
                                                 "claim_secret": derived.claimSecret])
            } catch {
                throw SpaceClaimError("Couldn't reach that space — check your connection and try again.")
            }
        }
        let used = "This invite has been used or is no longer valid. Ask for a new one."

        if let w = info.wrapped, !w.isEmpty {
            struct InvitePayload: Decodable { let priv: String?; let threadKey: String? }
            guard let payload = try? derived.wrapKey.decryptJSON(InvitePayload.self, blob: w),
                  payload.priv == nil, // an add-device link: you're already signed in here
                  let tk = payload.threadKey, let raw = Data(base64urlEncoded: tk),
                  let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: existing.userPub)
            else { return .open }
            let r = try await adoptCall(wrapped: wrapped)
            // A refusal here is usually your OWN invite (you tapped the link
            // you sent — the server won't DM you with yourself) or one
            // already spent. Either way you're in the space: open it, never
            // an error card over a space you belong to.
            guard r.ok == true, let tid = r.thread_id, !tid.isEmpty else { return .open }
            return .openThread(tid)
        }
        if info.grants_admin == true {
            let r = try await adoptCall(wrapped: "")
            guard r.ok == true else { throw SpaceClaimError(used) }
            return .promoted
        }
        return .open
    }

    /// The invite secret from a `#fragment`: strip the "e1." app-hint prefix
    /// and any "~<suggested name>" tail (invite.js parseInviteFragment).
    static func inviteSecret(fromFragment fragment: String) -> String? {
        var f = fragment
        if f.hasPrefix("e1.") { f = String(f.dropFirst(3)) }
        if let tilde = f.firstIndex(of: "~") { f = String(f[..<tilde]) }
        return f.isEmpty ? nil : f
    }

    /// The "~<encoded name>" tail some links carry (invite.js: the inviter's
    /// suggestion / an add-device link's owner) — never sent to any server.
    /// Sealed instances append a third "~<branding key>" slot
    /// (docs/no-plaintext.md); it is not part of the name.
    static func suggestedName(fromFragment fragment: String) -> String? {
        var slots = fragmentSlots(fragment)
        guard slots.count >= 2 else { return nil }
        if slots.count >= 3, isBrandingKey(slots[slots.count - 1]) { slots.removeLast() }
        let raw = slots[1...].joined(separator: "~") // legacy links may carry a raw "~" in the name
        let name = raw.removingPercentEncoding ?? raw
        return name.isEmpty ? nil : name
    }

    /// The branding key from a sealed instance's link (the third fragment
    /// slot) — held for the sealed-branding rendering path; never sent to any
    /// server. Nil when the link predates sealing or the tail isn't key-shaped.
    static func brandingKey(fromFragment fragment: String) -> String? {
        let slots = fragmentSlots(fragment)
        guard slots.count >= 3, isBrandingKey(slots[slots.count - 1]) else { return nil }
        return slots[slots.count - 1]
    }

    private static func fragmentSlots(_ fragment: String) -> [String] {
        var f = fragment
        if f.hasPrefix("e1.") { f = String(f.dropFirst(3)) }
        return f.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
    }

    /// invite.js BRANDING_KEY_RE: lowercase base32, 8–32 chars.
    private static func isBrandingKey(_ s: String) -> Bool {
        guard s.count >= 8, s.count <= 32 else { return false }
        return s.allSatisfy { ("a"..."z").contains($0) || ("2"..."7").contains($0) }
    }

    private static func getJSON<T: Decodable>(_ url: URL) async throws -> T {
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func postJSON<T: Decodable>(_ url: URL, body: [String: Any]) async throws -> T {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// ---- minimal native setup (the conversation's side effects, sans script) ----

public enum SpaceSetup {
    /// Name the space and mark setup done — the two server-visible effects of
    /// the web setup conversation a native creator needs (the rest — photo,
    /// contact details — live in the Admin app / admin console). The claimed
    /// device token authorises both: its user holds the admin role
    /// (requireAdmin's second door), so no admin token ever touches the app.
    /// Member invites default ON, matching the seeded LCHAT_SKIP_SETUP posture.
    /// The name is plaintext branding by design (it must render where no key
    /// exists yet); the member's own screen name is NOT sent — that stays E2E.
    @discardableResult
    public static func finish(origin: String, token: String, name: String) async -> Bool {
        guard let base = URL(string: origin) else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var ok = true
        if !trimmed.isEmpty {
            // setGroup clears any field it isn't sent; a fresh space has an
            // empty trio, so sending empties alongside the name is faithful.
            ok = await retrying { await post(base, "/api/admin/group", token: token,
                                             json: ["name": String(trimmed.prefix(60)),
                                                    "admin_name": "", "admin_email": ""]) } && ok
        }
        // setup_complete is the reaper's not-abandoned signal — worth retries.
        ok = await retrying { await post(base, "/api/admin/settings", token: token,
                                         json: ["user_invites": true, "setup_complete": true]) } && ok
        return ok
    }

    /// Create the "setup" app-thread — Eleven's admin setup conversation, the
    /// thread the creator lands in (the web's resolveAppThread("setup"),
    /// natively): a self thread whose encrypted name_blob is {app, title},
    /// key wrapped only to us. Nil myUserId (roster lag) skips quietly.
    static func createSetupThread(_ inst: SavedInstance) async -> Bool {
        await createElevenThread(inst, app: "setup")
    }

    /// The setup thread's joiner-side twin (#1376): the "welcome" app-thread —
    /// Eleven's member welcome conversation (the web's
    /// resolveAppThread("welcome"), natively), where a fresh joiner is greeted
    /// and asked their name. Created by SpaceClaim for member/DM-invite joins.
    static func createWelcomeThread(_ inst: SavedInstance) async -> Bool {
        await createElevenThread(inst, app: "welcome")
    }

    private static func createElevenThread(_ inst: SavedInstance, app: String) async -> Bool {
        guard let base = inst.baseURL, !inst.myUserId.isEmpty else { return false }
        let api = LChatAPI(baseURL: base, token: inst.deviceToken)
        let userPub = inst.userPub
        let built: (nameBlob: String, wrapped: String)? =
            await Task.detached(priority: .userInitiated) {
                let raw = ECIES.randomAESKey()
                guard let key = try? GroupKey(rawKey: raw),
                      let nameBlob = try? key.encryptJSON(["app": app, "title": "Eleven"]),
                      let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: userPub)
                else { return nil }
                return (nameBlob, wrapped)
            }.value
        guard let built else { return false }
        if case .success = await api.createThread(kind: "self", nameBlob: built.nameBlob,
                                                  members: [["user_id": inst.myUserId,
                                                             "wrapped": built.wrapped]]) {
            return true
        }
        return false
    }

    /// Up to three attempts with a short breath between — the call runs right
    /// after the instance's first health check, when a hiccup is most likely.
    private static func retrying(_ op: () async -> Bool) async -> Bool {
        for attempt in 0..<3 {
            if await op() { return true }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 400_000_000) }
        }
        return false
    }

    private static func post(_ base: URL, _ path: String, token: String,
                             json: [String: Any]) async -> Bool {
        var req = URLRequest(url: base.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: json)
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}
