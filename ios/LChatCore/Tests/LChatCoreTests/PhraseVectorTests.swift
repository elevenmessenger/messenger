import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 Phrase sign-in's cross-language contract, read from the SOURCE TREE —
// the same home/test/phrase.vectors.json the web (home/test/phrase.test.mjs)
// and the Go server (home/phrase_test.go) run, so there's no copied fixture
// to drift. Natives must derive the same lookup id, public key and KEK from
// the same canonical phrase, sign bytes home verifies, open the web's
// phrase wrap, and agree on every strength boundary.
final class PhraseVectorTests: XCTestCase {
    private static var repo: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
    }

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repo.appending(path: "home/test/phrase.vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testConstantsMatchTheVectors() throws {
        let v = try vectors()
        XCTAssertEqual(v["version"] as? String, Phrase.version)
        XCTAssertEqual(v["entry"] as? String, Phrase.entry)
        let kdf = try XCTUnwrap(v["kdf"] as? [String: Any])
        XCTAssertEqual((kdf["iterations"] as? NSNumber)?.uint32Value, Phrase.iterations)
        XCTAssertEqual(kdf["salt"] as? String, Phrase.version)
        let hkdf = try XCTUnwrap(v["hkdf"] as? [String: Any])
        XCTAssertEqual(hkdf["lookup_info"] as? String, Phrase.infoLookup)
        XCTAssertEqual(hkdf["auth_info"] as? String, Phrase.infoAuth)
        XCTAssertEqual(hkdf["kek_info"] as? String, Phrase.infoKEK)
    }

    func testNormalisationCases() throws {
        let cases = try XCTUnwrap(try vectors()["normalise"] as? [[String: String]])
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            XCTAssertEqual(Phrase.normalise(try XCTUnwrap(c["input"])), c["canonical"],
                           "normalise \(c["input"] ?? "")")
        }
        // The JS \s set, not Character.isWhitespace: NEL is not a separator.
        XCTAssertEqual(Phrase.normalise("a\u{0085}b"), "a\u{0085}b")
        XCTAssertEqual(Phrase.normalise("a\u{FEFF}b"), "a-b")
        // JS's toLowerCase applies the Final_Sigma rule ("ΣΑΣ" → "σας").
        XCTAssertEqual(Phrase.normalise("ΣΑΣ ΟΔΟΣ"), "σας-οδος")
        // The end trim is per SCALAR, like JS's /^-|-$/: a combining mark
        // after an edge "-" makes one grapheme with it, but the web still
        // drops the "-" and keeps the mark. Expected values computed with
        // node: s.normalize("NFKC").toLowerCase()
        //   .replace(/[\s-]+/g,"-").replace(/^-|-$/g,"")
        XCTAssertEqual(Phrase.normalise("-\u{301}maple"), "\u{301}maple")
        XCTAssertEqual(Phrase.normalise("maple orbit-\u{301}"), "maple-orbit-\u{301}")
        XCTAssertEqual(Phrase.normalise("-\u{301}maple-\u{301}"), "\u{301}maple-\u{301}")
    }

    /// Every derived value, byte for byte; the signature by verification
    /// (CryptoKit's Ed25519 may randomise, so equality isn't the contract —
    /// home verifies).
    func testDerivationsMatchTheWeb() throws {
        let v = try vectors()
        let sig = try XCTUnwrap(v["sig"] as? [String: Any])
        let rpID = try XCTUnwrap(sig["rp_id"] as? String)
        let challengeB64 = try XCTUnwrap(sig["challenge_b64u"] as? String)
        let challenge = try XCTUnwrap(Data(base64urlEncoded: challengeB64))
        XCTAssertEqual(sig["purpose"] as? String, Phrase.Purpose.login.rawValue)
        let dekRaw = try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(v["dek_raw"] as? String)))
        let cases = try XCTUnwrap(v["cases"] as? [[String: String]])
        XCTAssertEqual(cases.count, 3)
        for c in cases {
            let input = try XCTUnwrap(c["input"])
            let canonical = Phrase.normalise(input)
            XCTAssertEqual(canonical, c["canonical"])
            let keys = try Phrase.derive(canonical)
            XCTAssertEqual(keys.lookupID, c["lookup_id"], "lookup_id \(input)")
            XCTAssertEqual(keys.publicKey, c["pubkey"], "pubkey \(input)")
            XCTAssertEqual(Phrase.kekCheck(keys.kek), c["kek_check"], "kek_check \(input)")

            let msg = try Phrase.authMessage(purpose: .login, challenge: challenge, rpID: rpID)
            let pub = try Curve25519.Signing.PublicKey(
                rawRepresentation: try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(c["pubkey"]))))
            let webSig = try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(c["sig"])))
            XCTAssertTrue(pub.isValidSignature(webSig, for: msg), "the web's sig verifies \(input)")
            let mine = try XCTUnwrap(Data(base64urlEncoded:
                try Phrase.sign(keys, purpose: .login, challengeB64u: challengeB64, rpID: rpID)))
            XCTAssertTrue(pub.isValidSignature(mine, for: msg), "our sig verifies \(input)")
            // The register-purpose signature verifies under the same key.
            let regMsg = try Phrase.authMessage(purpose: .register, challenge: challenge, rpID: rpID)
            let webReg = try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(c["sig_register"])))
            XCTAssertTrue(pub.isValidSignature(webReg, for: regMsg), "the web's sig_register verifies \(input)")
            XCTAssertFalse(pub.isValidSignature(webReg, for: msg), "a register sig is no login sig")
            // Purpose and RP are bound in: the same signature fails elsewhere.
            XCTAssertFalse(pub.isValidSignature(mine, for:
                try Phrase.authMessage(purpose: .register, challenge: challenge, rpID: rpID)))
            XCTAssertFalse(pub.isValidSignature(mine, for:
                try Phrase.authMessage(purpose: .login, challenge: challenge, rpID: "evil.example")))

            // The web's wrap opens to the shared fixture DEK under our KEK.
            let dek = try Phrase.unwrap(try XCTUnwrap(c["phrase_wrap"]), kek: keys.kek)
            XCTAssertEqual(dek.withUnsafeBytes { Data($0) }, dekRaw)
            // …and ours opens back under the same KEK (fresh IV each time).
            let rewrap = try Phrase.wrap(SymmetricKey(data: dekRaw), kek: keys.kek)
            XCTAssertEqual(try Phrase.unwrap(rewrap, kek: keys.kek).withUnsafeBytes { Data($0) }, dekRaw)
        }
    }

    func testWrongPhraseDoesNotOpenTheWrap() throws {
        let c = try XCTUnwrap((try vectors()["cases"] as? [[String: String]])?.first)
        let wrong = try Phrase.derive("maple-orbit-gravel-tundra-pickle-sonar-velvets")
        XCTAssertThrowsError(try Phrase.unwrap(try XCTUnwrap(c["phrase_wrap"]), kek: wrong.kek))
    }

    func testAuthMessageShape() throws {
        let challenge = Data((0..<32).map { UInt8($0) })
        let m = try Phrase.authMessage(purpose: .register, challenge: challenge, rpID: "h.example")
        var want = Data("eleven-phrase-auth-v1".utf8)
        want.append(0); want.append(Data("register".utf8)); want.append(0)
        want.append(challenge); want.append(Data("h.example".utf8))
        XCTAssertEqual(m, want)
        XCTAssertThrowsError(try Phrase.authMessage(purpose: .login, challenge: Data(count: 31), rpID: "x"))
    }

    // ---- strength --------------------------------------------------------------

    func testEveryStrengthCase() throws {
        let s = try XCTUnwrap(try vectors()["strength"] as? [String: Any])
        XCTAssertEqual((s["floor_bits"] as? NSNumber)?.doubleValue, PhraseWords.floorBits)
        XCTAssertEqual((s["min_word_len"] as? NSNumber)?.intValue, PhraseWords.minWordLength)
        XCTAssertEqual(try XCTUnwrap((s["word_bits"] as? NSNumber)?.doubleValue), PhraseWords.wordBits, accuracy: 1e-6)
        let cases = try XCTUnwrap(s["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 10)
        for c in cases {
            let note = c["note"] as? String ?? "?"
            let slots = try XCTUnwrap(c["slots"] as? [[String: Any]]).map {
                PhraseWords.Slot(text: $0["text"] as? String ?? "", random: $0["random"] as? Bool ?? false)
            }
            let state = PhraseWords.State(slots: slots, drawn: try XCTUnwrap((c["drawn"] as? NSNumber)?.intValue))
            let got = PhraseWords.strength(state)
            XCTAssertEqual(got.bits, try XCTUnwrap((c["bits"] as? NSNumber)?.doubleValue), accuracy: 0.0005, note)
            XCTAssertEqual(got.ok, c["ok"] as? Bool, note)
            XCTAssertEqual(got.problems.map(\.rawValue), c["problems"] as? [String], note)
        }
    }

    // ---- the wordlist --------------------------------------------------------

    /// The bundled list equals the web's vendored one, word for word, in order.
    func testWordlistEqualsTheWebList() throws {
        let src = try String(contentsOf: Self.repo.appending(path: "home/web/static/vendor/eff-large-wordlist.mjs"),
                             encoding: .utf8)
        XCTAssertTrue(src.contains("addd35536511597a02fa0a9ff1e5284677b8883b83e986e43f15a3db996b903e"))
        let web = src.split(separator: "\n").compactMap { line -> String? in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("\""), t.hasSuffix("\",") else { return nil }
            return String(t.dropFirst().dropLast(2))
        }
        XCTAssertEqual(web.count, 7776)
        XCTAssertEqual(PhraseWords.words, web)
        XCTAssertEqual(Set(PhraseWords.words).count, 7776)
    }

    func testRandomWordRejectsTheBiasedTail() {
        // Values at or past the limit are redrawn, never folded by modulo.
        var draws: [UInt32] = [UInt32.max, PhraseWords.limit + 1, 7777]
        let w = PhraseWords.randomWord { draws.removeFirst() }
        XCTAssertEqual(w, PhraseWords.words[1])
        XCTAssertTrue(draws.isEmpty)
        XCTAssertEqual(PhraseWords.randomWord { PhraseWords.limit }, PhraseWords.words[Int(PhraseWords.limit % 7776)])
    }

    // ---- the card's state ------------------------------------------------------

    private func seq() -> () -> UInt32 {
        var n: UInt32 = 0
        return { defer { n += 1 }; return n }
    }

    func testCardStateRules() {
        let r = seq()
        var s = PhraseWords.State.fresh(r)
        XCTAssertEqual(s.slots.count, 7)
        XCTAssertEqual(s.drawn, 7)
        XCTAssertTrue(s.strength.ok)
        // Typing over one word: yours, earns nothing, still at the floor.
        s = s.typed(0, "herbert")
        XCTAssertFalse(s.slots[0].random)
        XCTAssertTrue(s.strength.ok)
        // Putting a random word back exactly as drawn keeps it random.
        let back = s.typed(1, s.slots[1].text)
        XCTAssertTrue(back.slots[1].random)
        // A second typed word drops below the floor; one added word isn't
        // enough (the vectors' "two typed, one added"), two are.
        s = s.typed(1, "park")
        XCTAssertEqual(s.strength.problems, [.tooWeak])
        s = s.addingRandom(r)
        XCTAssertEqual(s.drawn, 8)
        XCTAssertEqual(s.strength.problems, [.tooWeak])
        s = s.addingRandom(r)
        XCTAssertEqual(s.drawn, 9)
        XCTAssertTrue(s.strength.ok)
        // Removing never refunds a draw.
        let removed = s.removing(8)
        XCTAssertEqual(removed.drawn, 9)
        // Rerolling counts a draw.
        XCTAssertEqual(s.rerolled(2, r).drawn, 10)
    }

    func testASpaceSplitsIntoNewTypedBoxes() {
        let s = PhraseWords.State(slots: [.init(text: "abacus", random: true), .init(text: "zoom", random: true)],
                                  drawn: 2)
        let a = s.editing(0, to: "in the")
        XCTAssertEqual(a.state.slots.map(\.text), ["in", "the", "zoom"])
        XCTAssertEqual(a.state.slots.map(\.random), [false, false, true])
        XCTAssertEqual(a.focus, 1)
        // A trailing space opens an empty box to type into.
        let b = s.editing(1, to: "zoom ")
        XCTAssertEqual(b.state.slots.map(\.text), ["abacus", "zoom", ""])
        XCTAssertTrue(b.state.slots[1].random, "the drawn word stands, untouched")
        XCTAssertEqual(b.focus, 2)
        // A leading space opens a box BEFORE this one.
        let c = s.editing(1, to: " zoom")
        XCTAssertEqual(c.state.slots.map(\.text), ["abacus", "", "zoom"])
        XCTAssertEqual(c.focus, 1)
        // Only spaces empties the box (it becomes yours).
        let d = s.editing(0, to: "   ")
        XCTAssertEqual(d.state.slots[0], .init(text: "", random: false))
        XCTAssertEqual(d.state.drawn, 2)
    }

    // ---- the vault edits ---------------------------------------------------------

    /// The phrase entry and obj.phrase survive every native writer — the
    /// forward-compat rule (vault-keys.vectors.json) applied to the new kind.
    func testPhraseEntrySurvivesNativeSeals() throws {
        let dek = HomeCrypto.generateDEK()
        let kek = SymmetricKey(size: .bits256)
        let wrap = try Phrase.wrap(dek, kek: kek)
        XCTAssertEqual(HomeDeviceKey.kind(of: Phrase.entry), .unknown)
        let base: [String: Any] = ["v": 1, "servers": [[String: Any]](), "future": ["x": 1]]
        let added = Phrase.withPhraseWrap(obj: base, keys: ["credABC": "wrapped"], wrap: wrap, added: 1_762_000_000_000)
        XCTAssertEqual(Phrase.addedAt(obj: added.obj), 1_762_000_000_000)
        let envelope = try HomeVault.sealRawObject(added.obj, keys: added.keys, dek: dek)

        func assertKept(_ env: Data, _ what: String) throws {
            let keys = try HomeCrypto.unpack(env).keys
            XCTAssertEqual(keys[Phrase.entry], wrap, what)
            XCTAssertEqual(keys["credABC"], "wrapped", what)
            let obj = try HomeVault.openRawObject(env, dek: dek)
            XCTAssertEqual(Phrase.addedAt(obj: obj), 1_762_000_000_000, what)
            XCTAssertNotNil(obj["future"], what)
            XCTAssertEqual(try Phrase.unwrap(XCTUnwrap(keys[Phrase.entry]), kek: kek).withUnsafeBytes { Data($0) },
                           dek.withUnsafeBytes { Data($0) }, what)
        }

        // HomeVault.seal (typed overlay)
        let contents = try HomeVault.open(envelope, dek: dek)
        try assertKept(try HomeVault.seal(contents, existingEnvelope: envelope, dek: dek), "HomeVault.seal")
        // HomeSync.push's patch + raw re-seal
        let inst = SavedInstance(origin: "https://a.example", deviceToken: "t", screenName: "Me",
                                 userPub: "p", userPriv: "q")
        let patched = HomeSync.patchedVault(try HomeVault.openRawObject(envelope, dek: dek), instances: [inst])
        try assertKept(try HomeVault.sealRawObject(patched, existingEnvelope: envelope, dek: dek), "push")
        // This device's wrap being added
        let priv = P256.KeyAgreement.PrivateKey()
        let device = HomeDeviceKey.fixture(id: "AAAAAAAAAAAAAAAAAAAAAA", privPkcs8B64: priv.derRepresentation.base64urlEncodedString(),
                                           pub: priv.publicKey.x963Representation.base64urlEncodedString(),
                                           label: "Eleven on iPhone", checks: [])
        guard case .sealed(let withDevice) = try HomeSync.addingDeviceWrap(envelope, dek: dek, device: device, now: 1)
        else { return XCTFail("expected a device wrap edit") }
        try assertKept(withDevice, "addingDeviceWrap")
        // A header-only rekey (sign-out's retire)
        var keys = try HomeCrypto.unpack(envelope).keys
        keys.removeValue(forKey: "credABC")
        XCTAssertEqual(try HomeCrypto.unpack(try HomeCrypto.rekey(envelope, keys: keys)).keys[Phrase.entry], wrap)

        // Removing takes exactly the phrase's two pieces.
        let gone = Phrase.withoutPhrase(obj: added.obj, keys: added.keys)
        XCTAssertNil(gone.keys[Phrase.entry])
        XCTAssertNil(gone.obj["phrase"])
        XCTAssertEqual(gone.keys["credABC"], "wrapped")
        XCTAssertNotNil(gone.obj["future"])
    }

    func testOpenWithAPhrase() throws {
        let dek = HomeCrypto.generateDEK()
        let keys = try Phrase.keys(fromSeed: Data(repeating: 7, count: 32))
        let next = Phrase.withPhraseWrap(obj: ["v": 1, "servers": [[String: Any]]()], keys: [:],
                                         wrap: try Phrase.wrap(dek, kek: keys.kek), added: 5)
        let env = try HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek)
        XCTAssertNotNil(Phrase.open(env, keys: keys))
        XCTAssertNil(Phrase.open(env, keys: try Phrase.keys(fromSeed: Data(repeating: 8, count: 32))))
        XCTAssertTrue(Phrase.hasEntry(next.keys))
        XCTAssertFalse(Phrase.hasEntry(["credABC": "x"]))
    }

    func testWaysToUnlockGrouping() {
        let obj: [String: Any] = [
            "devices": ["AAAAAAAAAAAAAAAAAAAAAA": ["label": "Safari on Mac", "added": 10]],
            "methods": ["passkey/credOpen": ["label": "1Password"]],
            "phrase": ["added": 1_700_000_000_000],
        ]
        let keys = ["device/AAAAAAAAAAAAAAAAAAAAAA": "w", "credOpen": "w", "phrase/v1": "w", "future/x": "w"]
        let anchors = [HomeClient.AnchorEntry(kind: "passkey", id: "credSignsOnly"),
                       HomeClient.AnchorEntry(kind: "passkey", id: "credOpen"),
                       HomeClient.AnchorEntry(kind: "siwa", id: "s"),
                       HomeClient.AnchorEntry(kind: "phrase", id: "phrase")]
        let ways = HomeSync.unlockWays(obj: obj, keys: keys, anchors: anchors, currentID: "", version: "4")
        XCTAssertEqual(ways.rows.map(\.label), ["Safari on Mac"])
        XCTAssertEqual(ways.passwordManager, [
            .init(id: "credSignsOnly", label: "A key in your password manager", opens: false),
            .init(id: "credOpen", label: "1Password", opens: true),
        ])
        XCTAssertTrue(ways.hasPhrase)
        XCTAssertEqual(ways.phraseAdded, 1_700_000_000_000)
        XCTAssertEqual(ways.others, 1, "only the unknown future kind")
        XCTAssertTrue(ways.saved)
        XCTAssertEqual(ways.unlockCount, 4)
        XCTAssertFalse(HomeSync.unlockWays(obj: [:], keys: [:], anchors: [], currentID: "", version: "0").saved)
        // Home's listing is the truth: a wrap without a phrase row isn't a phrase…
        XCTAssertFalse(HomeSync.unlockWays(obj: obj, keys: keys, anchors: Array(anchors.prefix(3)),
                                           currentID: "", version: "4").hasPhrase)
        // …and only an unloaded listing lets the vault's wrap stand in.
        XCTAssertTrue(HomeSync.unlockWays(obj: obj, keys: keys, anchors: nil, currentID: "", version: "4").hasPhrase)
    }

    func testAccountTag() {
        // Bytes ≥ 240 are discarded; the rest index b % 30.
        var bytes: [UInt8] = [240, 255, 0, 29, 30, 239]
        let tag = Phrase.newAccountTag { bytes.removeFirst() }
        XCTAssertEqual(tag, "A9A9")
        XCTAssertTrue(bytes.isEmpty)
        for _ in 0..<50 {
            let t = Phrase.newAccountTag()
            XCTAssertEqual(Phrase.accountTag(of: ["accountTag": t]), t)
            XCTAssertTrue(t.allSatisfy { "ABCDEFGHJKMNPQRSTVWXYZ23456789".contains($0) })
        }
        XCTAssertEqual(Phrase.accountTag(of: ["accountTag": "k7qx"]), "")
        XCTAssertEqual(Phrase.accountTag(of: ["accountTag": "K7QXZ"]), "")
        XCTAssertEqual(Phrase.username(tag: "K7QX"), "Eleven account · K7QX")
        XCTAssertEqual(Phrase.username(tag: ""), "Eleven account")
        // Made once, never changed: a vault's tag survives a replace.
        let first = Phrase.withPhraseWrap(obj: [:], keys: [:], wrap: "w", added: 1, tag: "K7QX")
        XCTAssertEqual(Phrase.accountTag(of: first.obj), "K7QX")
        let again = Phrase.withPhraseWrap(obj: first.obj, keys: first.keys, wrap: "w2", added: 2, tag: "ZZZZ")
        XCTAssertEqual(Phrase.accountTag(of: again.obj), "K7QX")
        // Removing the phrase keeps the tag (it names the account, not the phrase).
        XCTAssertEqual(Phrase.accountTag(of: Phrase.withoutPhrase(obj: again.obj, keys: again.keys).obj), "K7QX")
    }

    // ---- home's answers, the proof pocket, the field's brake --------------------

    func testErrorMapping() {
        XCTAssertEqual(HomeClient.phraseError(status: 401, text: "That phrase didn't match\n"), .notMatched)
        XCTAssertEqual(HomeClient.phraseError(status: 429, text: "Too many tries"), .rateLimited)
        XCTAssertEqual(HomeClient.phraseError(status: 401, text: "Confirm it's you first"), .confirm)
        XCTAssertEqual(HomeClient.phraseError(status: 403, text: "That confirmation was for a different account"),
                       .wrongAccount)
        XCTAssertEqual(HomeClient.phraseError(status: 409, text: "version conflict"), .vaultChanged)
        XCTAssertEqual(HomeClient.phraseError(status: 409, text: "That phrase is already in use — make a new one"),
                       .phraseTaken)
        XCTAssertEqual(HomeClient.phraseError(status: 409, text: "that's the last way into this account — add another way to sign in before removing it"),
                       .lastMethod)
        // The two "last way" guards say different things: the account's
        // last sign-in method vs the vault's last key (home.js's two lines).
        XCTAssertEqual(PhraseError.lastMethod.removeMessage,
                       "That’s the last way into your account — add another way to sign in before removing it.")
        XCTAssertEqual(PhraseError.lastWayIn.removeMessage,
                       "That’s the only thing that can open your spaces — add another way to unlock before removing it.")
        XCTAssertEqual(PhraseError.confirm.removeMessage,
                       "That took a little while — confirm it’s you again, then remove it.")
        XCTAssertEqual(PhraseError.failed(500, "x").removeMessage, "Couldn’t remove it.")
        XCTAssertEqual(HomeClient.phraseError(status: 404, text: "no phrase on this account"), .noPhrase)
        XCTAssertEqual(HomeClient.phraseError(status: 500, text: "db error"), .failed(500, "db error"))
    }

    @MainActor
    func testProofPocket() {
        HomeCeremonyProof.drop()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertNil(HomeCeremonyProof.fresh(now: t0))
        HomeCeremonyProof.note("p1", now: t0)
        XCTAssertEqual(HomeCeremonyProof.fresh(minimum: HomeCeremonyProof.minimumForMaking, now: t0), "p1")
        // With under three minutes left it's too short to start making one…
        let later = t0.addingTimeInterval(2.5 * 60)
        XCTAssertNil(HomeCeremonyProof.fresh(minimum: HomeCeremonyProof.minimumForMaking, now: later))
        // …but still good to spend.
        XCTAssertEqual(HomeCeremonyProof.fresh(now: later), "p1")
        XCTAssertNil(HomeCeremonyProof.fresh(now: t0.addingTimeInterval(5 * 60 + 1)))
        HomeCeremonyProof.note(nil, now: later)
        XCTAssertEqual(HomeCeremonyProof.fresh(now: later), "p1", "a nil proof never clears a held one")
        HomeCeremonyProof.drop()
    }

    func testEntryGate() {
        var g = PhraseEntryGate()
        let t0 = Date()
        for _ in 0..<4 { XCTAssertEqual(g.failed(.notMatched, now: t0), PhraseCopy.t("signin.notMatched")) }
        XCTAssertFalse(g.locked(now: t0))
        XCTAssertEqual(g.failed(.notMatched, now: t0), PhraseCopy.t("signin.rateLimited"))
        XCTAssertTrue(g.locked(now: t0.addingTimeInterval(59)))
        XCTAssertFalse(g.locked(now: t0.addingTimeInterval(61)))
        var h = PhraseEntryGate()
        XCTAssertEqual(h.failed(.rateLimited, now: t0), PhraseCopy.t("signin.rateLimited"))
        XCTAssertTrue(h.locked(now: t0))
        // Anything else at the entry field is the web's plain fallback — never
        // the make-a-phrase lines (saveMessage) — and it costs no try.
        var f = PhraseEntryGate()
        for e: PhraseError in [.confirm, .failed(0, ""), .vaultChanged, .wrongAccount, .notSaved] {
            XCTAssertEqual(f.failed(e, now: t0), "Something went wrong — try again.")
        }
        XCTAssertEqual(f.misses, 0)
        XCTAssertFalse(f.locked(now: t0))
    }

    func testCopyFillsPlaceholders() {
        XCTAssertEqual(PhraseCopy.t("card.wordLabel", ["n": "3"]), "Word 3")
        XCTAssertEqual(PhraseCopy.t("signin.remembered", ["device": "iPhone"]),
                       "Unlocked. This iPhone will open your spaces from now on.")
        for (_, s) in PhraseCopy.strings {
            XCTAssertFalse(s.lowercased().contains("passkey"), "new copy never says passkey: \(s)")
            XCTAssertFalse(s.lowercased().contains("backup"), "new copy never says backup: \(s)")
        }
    }

    // ---- cost ----------------------------------------------------------------------

    /// PBKDF2-600k is the whole cost of one guess — and of one honest unlock.
    /// Logged so the number is visible in the run (the report quotes it).
    func testDerivationCost() throws {
        let start = Date()
        _ = try Phrase.derive("maple-orbit-gravel-tundra-pickle-sonar-velvet")
        let ms = Date().timeIntervalSince(start) * 1000
        print("PHRASE_PBKDF2_600K_MS=\(Int(ms))")
        XCTAssertLessThan(ms, 10_000)
    }
}
