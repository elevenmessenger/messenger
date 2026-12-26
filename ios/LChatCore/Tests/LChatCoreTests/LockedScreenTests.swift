import XCTest
@testable import LChatCore

// 🤖 The locked screen's rules (LockedScreen.swift): one message, one button,
// one quiet link, whatever the account has. The web's twin is
// home/test/lockedscreen.test.mjs.
final class LockedScreenTests: XCTestCase {
    private typealias Ways = LockedOut.Ways

    private func facts(_ ways: Ways?, _ change: (inout LockedScreen.Facts) -> Void = { _ in }) -> LockedScreen.Facts {
        var f = LockedScreen.Facts()
        f.deviceNoun = "iPhone"
        f.look = ways.map { LockedOut.Look(ways: $0) }
        change(&f)
        return f
    }
    private func screen(_ ways: Ways?, _ change: (inout LockedScreen.Facts) -> Void = { _ in }) -> LockedScreen {
        LockedScreen(facts(ways, change))
    }
    private func request(_ events: NewDeviceApproval.Event...) -> NewDeviceApproval {
        events.reduce(NewDeviceApproval()) { $0.step($1) }
    }
    private let asked = NewDeviceApproval.Event.opened(id: "r")
    private let coded = NewDeviceApproval.Event.contributed(pubA: "a", nonceA: "n", code: "482915")

    func testTheButtonIsTheBestWayInAndTheLinkAnswersIt() {
        let cases: [(Ways, LockedScreen.Main, LockedScreen.Link)] = [
            (Ways(phrase: true, passkey: true, device: true), .passkey, .otherWays),
            (Ways(phrase: true, device: true, lost: true), .device, .phraseOrOther),
            (Ways(device: true, fresh: true), .device, .noDevice),
            (Ways(phrase: true, lost: true), .phrase, .lostPhrase),
            (Ways(fresh: true), .device, .noDevice),
            (Ways(), .device, .otherWays), // the read didn't answer: never hide a way in
        ]
        for (ways, main, link) in cases {
            let s = screen(ways)
            XCTAssertEqual(s.main, main, "\(ways)")
            XCTAssertEqual(s.link, link, "\(ways)")
            XCTAssertEqual(s.title, "Unlock your spaces")
            XCTAssertEqual(s.line, "Your spaces are locked on this iPhone. Unlock them once and it’ll remember.")
        }
        XCTAssertEqual(LockedScreen.words(.phraseOrOther), "Use your phrase or another way")
    }

    func testAPasskeyThatWasTriedStopsLeadingAndStaysInTheSheet() {
        let cases: [(Ways, LockedScreen.Main, LockedScreen.Link)] = [
            (Ways(phrase: true, passkey: true, device: true), .device, .phraseOrOther),
            (Ways(passkey: true, device: true), .device, .otherWays),
            (Ways(phrase: true, passkey: true), .phrase, .otherWays),
            (Ways(passkey: true), .device, .otherWays), // a device where it does work can approve this one
        ]
        for (ways, main, link) in cases {
            let look = LockedOut.Look(ways: ways, tried: .wrongKey)
            let s = screen(ways) { $0.look = look }
            XCTAssertEqual(s.main, main, "\(ways)")
            XCTAssertEqual(s.link, link, "\(ways)")
            XCTAssertTrue(OtherWays(look, lead: main).passkey, "\(ways)")
            XCTAssertEqual(OtherWays(look, lead: main).note, "")
            XCTAssertEqual(s.line, LockoutCopy.t("locked.why.wrongKey"))
        }
    }

    func testAKeyThatOnlySignsInSaysSoAndAnotherOneStillLeads() {
        let look = LockedOut.Look(ways: Ways(passkey: true, device: true), tried: .noKey)
        XCTAssertEqual(screen(nil) { $0.look = look }.main, .passkey, "a different key")
        XCTAssertEqual(screen(nil) { $0.look = look }.line, LockoutCopy.t("locked.why.noKey"))
        XCTAssertEqual(screen(nil) { $0.look = look; $0.status = "That didn't work." }.line, "That didn't work.")
    }

    func testOfflineOffersOnlyTryAgain() {
        let s = screen(Ways(phrase: true, passkey: true, device: true)) { $0.recheck = .failed }
        XCTAssertEqual(s.main, .retry)
        XCTAssertNil(s.link)
        XCTAssertEqual(s.title, "")
        XCTAssertEqual(s.line, SealedRecheck.failedLine)
    }

    func testItNeverSaysLockedBeforeItKnows() {
        for state in [SealedRecheck.State.unknown, .checking] {
            let s = screen(Ways(device: true)) { $0.recheck = state }
            XCTAssertEqual(s.line, SealedRecheck.checkingLine)
            XCTAssertNil(s.main)
            XCTAssertNil(s.link)
            XCTAssertTrue(s.waiting)
        }
        XCTAssertNil(screen(nil).main, "the ways in are still being read")
    }

    func testWaitingHasNothingToPressButTheLink() {
        let both = Ways(phrase: true, device: true, lost: true)
        var s = screen(both) { $0.request = request(asked) }
        XCTAssertEqual(s.title, "Open Eleven on your other device")
        XCTAssertNil(s.main)
        XCTAssertEqual(s.link, .phraseOrOther)
        XCTAssertTrue(s.waiting)
        s = screen(both) { $0.request = request(asked); $0.hinted = true }
        XCTAssertEqual(s.line, LockoutCopy.t("out.hint"), "the hint takes the line's place, never a second message")
    }

    func testTheCodes() {
        var s = screen(Ways(device: true)) { $0.request = request(asked, coded) }
        XCTAssertEqual([s.code, s.title], ["482915", "Same code on both?"])
        XCTAssertEqual(s.main, .codesMatch)
        XCTAssertEqual(s.link, .codesDontMatch)
        s = screen(Ways(device: true)) { $0.request = request(asked, coded, .confirmed) }
        XCTAssertEqual(s.code, "482915", "the other device's person may still be comparing")
        XCTAssertNil(s.main)
        s = screen(Ways(device: true)) { $0.request = request(asked, coded, .confirmed, .approved) }
        XCTAssertEqual([s.title, s.line], ["", "Unlocking your spaces…"])
        XCTAssertNil(s.link, "a second or two, and nothing to choose")
    }

    func testARequestThatEndedSaysWhyAndAsksAgain() {
        // A saved key usually leads; after asking a device, asking again does,
        // and the key is in the sheet.
        let all = Ways(passkey: true, device: true)
        for ev in [NewDeviceApproval.Event.declined, .expired, .failed] {
            let s = screen(all) { $0.request = request(asked, ev) }
            XCTAssertEqual(s.main, .askAgain)
            XCTAssertEqual(s.link, .otherWays)
            XCTAssertEqual(s.title, "")
            XCTAssertFalse(s.line.isEmpty)
        }
        let stopped = screen(all) { $0.request = request(asked, coded, .cancelled); $0.stopped = true }
        XCTAssertEqual(stopped.line, "Stopped. Nothing was shared.")
        XCTAssertEqual(screen(all) { $0.request = request(asked, .cancelled) }.main, .passkey, "taken back: as it was")
    }

    func testOneMessageAtATime() {
        XCTAssertEqual(screen(Ways(passkey: true)) { $0.status = "That didn't work." }.line, "That didn't work.")
        XCTAssertTrue(screen(Ways(device: true)) { $0.newKeyElsewhere = true }.line.hasPrefix("Your spaces got a new key"))
    }

    // ---- the sheet -------------------------------------------------------------------

    private func others(_ ways: Ways, _ lead: LockedScreen.Main) -> OtherWays {
        OtherWays(LockedOut.Look(ways: ways), lead: lead)
    }

    func testTheSheetListsWhatTheAccountHasExceptTheButton() {
        var o = others(Ways(phrase: true, passkey: true, device: true), .passkey)
        XCTAssertEqual([o.phrase, o.passkey, o.device, o.fresh], [true, false, true, false])
        o = others(Ways(phrase: true, passkey: true, device: true), .askAgain)
        XCTAssertEqual([o.phrase, o.passkey, o.device], [true, true, false])
        o = others(Ways(phrase: true, device: true, lost: true), .device)
        XCTAssertEqual([o.phrase, o.fresh, o.note.isEmpty], [true, true, true])
        o = others(Ways(), .device)
        XCTAssertEqual([o.phrase, o.passkey, o.fresh], [true, true, false], "unread: offer both, never Start fresh")
    }

    func testWithNothingLeftItSaysWhyTruthfully() {
        XCTAssertEqual(others(Ways(device: true, fresh: true), .device).note, LockoutCopy.t("out.sub"))
        XCTAssertEqual(others(Ways(phrase: true, lost: true), .phrase).note, LockoutCopy.t("ways.sub.phrase"))
        XCTAssertEqual(others(Ways(passkey: true), .passkey).note, "")
    }

    @MainActor func testEveryWordIsPlain() {
        let mains: [LockedScreen.Main] = [.retry, .device, .askAgain, .phrase, .codesMatch]
        let links: [LockedScreen.Link] = [.phraseOrOther, .otherWays, .noDevice, .lostPhrase, .codesDontMatch]
        for w in mains.map(LockedScreen.words) + links.map(LockedScreen.words) {
            XCTAssertFalse(w.isEmpty)
            XCTAssertFalse(w.contains("—"))
            XCTAssertFalse(w.lowercased().contains("passkey"))
        }
    }
}
