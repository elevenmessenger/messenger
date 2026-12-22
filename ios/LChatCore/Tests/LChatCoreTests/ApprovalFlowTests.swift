import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 The native approve-from-device flow's pure parts: the two state machines
// (ported test for test from home/test/approvals.test.mjs — the web's
// newDeviceStep / approverStep), the copy rules, and the whole exchange run
// in memory through HomeApproval exactly as the drivers sequence it —
// including a relay that puts its own keys in the middle and is caught by
// the codes differing.
final class ApprovalFlowTests: XCTestCase {
    private func run(_ s: NewDeviceApproval, _ events: [NewDeviceApproval.Event]) -> NewDeviceApproval {
        events.reduce(s) { $0.step($1) }
    }

    private func run(_ s: ApproverApproval, _ events: [ApproverApproval.Event]) -> ApproverApproval {
        events.reduce(s) { $0.step($1) }
    }

    // ---- the new device ----------------------------------------------------------

    func testNewDeviceClaimsOnlyAfterBothTheMatchAndTheApproval() {
        let base = run(NewDeviceApproval(), [.opened(id: "r1"), .contributed(pubA: "A", nonceA: "n", code: "123456")])
        XCTAssertEqual(base.phase, .comparing)
        // Approval arriving first never claims on its own.
        let approvedOnly = base.step(.approved)
        XCTAssertEqual(approvedOnly.phase, .comparing)
        XCTAssertEqual(approvedOnly.step(.confirmed).phase, .claiming)
        // The person's match first, then the approval.
        let confirmedOnly = base.step(.confirmed)
        XCTAssertEqual(confirmedOnly.phase, .comparing)
        XCTAssertEqual(confirmedOnly.step(.approved).phase, .claiming)
        XCTAssertEqual(run(confirmedOnly, [.approved, .claimed]).phase, .done)
    }

    func testNewDeviceIgnoresOutOfOrderAndTerminalEvents() {
        let idle = NewDeviceApproval()
        XCTAssertEqual(idle.step(.approved).phase, .idle)
        XCTAssertEqual(idle.step(.confirmed).phase, .idle)
        XCTAssertEqual(idle.step(.claimed).phase, .idle)
        let waiting = idle.step(.opened(id: "r"))
        XCTAssertEqual(waiting.step(.confirmed).phase, .waiting, "nothing to confirm before a code exists")
        let declined = waiting.step(.declined)
        XCTAssertEqual(declined.phase, .declined)
        XCTAssertEqual(declined.step(.contributed(pubA: "x", nonceA: "y", code: "1")).phase, .declined)
        XCTAssertEqual(declined.step(.restart).phase, .idle)
        // A second approver's values can't replace the ones the code covered.
        let comparing = waiting.step(.contributed(pubA: "A", nonceA: "n", code: "111111"))
        XCTAssertEqual(comparing.step(.contributed(pubA: "B", nonceA: "m", code: "222222")).pubA, "A")
    }

    // ---- the inbox -------------------------------------------------------------------

    // Test for test with "inbox: the newest waiting request…" in approvals.test.mjs.
    func testTheInboxTakesUpTheNewestWaitingRequest() {
        func at(_ id: String, _ created: Int, _ state: String = "waiting") -> [String: Any] {
            ["id": id, "commit": "c-" + id, "created": created, "state": state]
        }
        let newest = HomeClient.pickWaiting([at("old", 100), at("new", 200), at("mid", 150)])
        XCTAssertEqual(newest?.id, "new")
        XCTAssertEqual(newest?.commit, "c-new")
        // Same second: home's own order (newest first) stands.
        XCTAssertEqual(HomeClient.pickWaiting([at("b", 100), at("a", 100)])?.id, "b")
        // One this device is already part-way through isn't waiting.
        XCTAssertEqual(HomeClient.pickWaiting([at("mine", 300, "contributed"), at("w", 100)])?.id, "w")
        XCTAssertNil(HomeClient.pickWaiting([]))
        // Part-way through one: only what home lists ahead of it is newer.
        let list = [at("new", 100), at("mine", 100, "contributed"), at("old", 100)]
        XCTAssertEqual(HomeClient.pickNewer(list, than: "mine")?.id, "new")
        XCTAssertNil(HomeClient.pickNewer(Array(list.dropFirst()), than: "mine"), "an older leftover never takes over")
        XCTAssertEqual(HomeClient.pickNewer([at("new", 100), at("old", 90)], than: "gone")?.id, "new")
    }

    // ---- the approver ----------------------------------------------------------------

    func testApproveExistsOnlyAfterTheRevealMatchedThePinnedCommit() {
        let revealing = run(ApproverApproval(), [.review(id: "r1", commit: "C"), .contributed])
        XCTAssertEqual(revealing.phase, .revealing)
        XCTAssertEqual(revealing.commit, "C", "the commitment is pinned at review")
        XCTAssertEqual(revealing.step(.approve).phase, .revealing, "no approving before a verified code")
        let refused = revealing.step(.revealed(commitOK: false, code: "", label: "", pubN: ""))
        XCTAssertEqual(refused.phase, .refused)
        XCTAssertEqual(refused.step(.approve).phase, .refused)
        XCTAssertEqual(refused.step(.declined).phase, .declined)
        let ok = revealing.step(.revealed(commitOK: true, code: "123456", label: "Safari on Mac", pubN: "N"))
        XCTAssertEqual(ok.phase, .comparing)
        XCTAssertEqual(run(ok, [.approve, .approved]).phase, .done)
        XCTAssertEqual(ApproverApproval().step(.revealed(commitOK: true, code: "1", label: "", pubN: "")).phase, .idle)
    }

    // ---- copy -------------------------------------------------------------------------

    func testApprovePromptNamesAppsByDeviceAndBrowsersByName() {
        XCTAssertEqual(HomeApprovalCopy.approvePrompt(label: "Eleven on iPhone"), "Let this iPhone open your spaces?")
        XCTAssertEqual(HomeApprovalCopy.approvePrompt(label: "Eleven on Mac"), "Let this Mac open your spaces?")
        XCTAssertEqual(HomeApprovalCopy.approvePrompt(label: "Safari on Mac"), "Let Safari on Mac open your spaces?")
        XCTAssertEqual(HomeApprovalCopy.approvePrompt(label: ""), "Let this device open your spaces?")
    }

    func testCodeCaptionNamesTheScreenToLookAt() {
        XCTAssertEqual(HomeApprovalCopy.codeCaption(label: "Eleven on iPhone"), "The iPhone should show")
        XCTAssertEqual(HomeApprovalCopy.codeCaption(label: "Safari on Mac"), "The Mac should show")
        XCTAssertEqual(HomeApprovalCopy.codeCaption(label: "Firefox"), "The other device should show")
        XCTAssertEqual(HomeApprovalCopy.codeCaption(label: ""), "The other device should show")
    }

    func testRequesterCopyFollowsThePhase() {
        var s = NewDeviceApproval()
        XCTAssertEqual(HomeApprovalCopy.requesterLine(s, busy: false, deviceNoun: "iPhone"), "")
        XCTAssertEqual(HomeApprovalCopy.requesterTitle(s), "")
        s = s.step(.opened(id: "r"))
        XCTAssertEqual(HomeApprovalCopy.requesterTitle(s), "Open Eleven on your other device")
        XCTAssertEqual(HomeApprovalCopy.requesterLine(s, busy: false, deviceNoun: "iPhone", home: "home.example"),
                       "Open the Eleven app on your Mac or iPad, or go to home.example in a browser that already opens your spaces. Keep your list of spaces on screen there, not a chat, and it'll ask about this iPhone.")
        XCTAssertEqual(HomeApprovalCopy.requesterLine(s, busy: false, deviceNoun: "Mac", home: "home.example"),
                       "Open the Eleven app on your iPhone or iPad, or go to home.example in a browser that already opens your spaces. Keep your list of spaces on screen there, not a chat, and it'll ask about this Mac.")
        s = s.step(.contributed(pubA: "A", nonceA: "n", code: "123456"))
        XCTAssertEqual(HomeApprovalCopy.requesterTitle(s), "Same code on both?")
        XCTAssertEqual(HomeApprovalCopy.requesterLine(s, busy: false, deviceNoun: "Mac"),
                       "Your other device is showing a code too. Check they match.")
        let stopped = s.step(.cancelled)
        XCTAssertEqual(HomeApprovalCopy.requesterLine(stopped, busy: false, deviceNoun: "Mac", stopped: true),
                       "Stopped. Nothing was shared.")
        XCTAssertEqual(HomeApprovalCopy.requesterLine(stopped, busy: false, deviceNoun: "Mac"), "")
        s = s.step(.confirmed)
        XCTAssertEqual(HomeApprovalCopy.requesterTitle(s), "Now tap Allow on your other device")
        let failed = s.step(.failed)
        XCTAssertTrue(HomeApprovalCopy.requesterLine(failed, busy: true, deviceNoun: "Mac").hasPrefix("Too many tries"))
        XCTAssertTrue(HomeApprovalCopy.requesterLine(failed, busy: false, deviceNoun: "Mac").hasPrefix("Something went wrong"))
    }

    func testApproverScreenHasNoAllowButtonOutsideComparing() {
        var s = ApproverApproval()
        XCTAssertEqual(HomeApprovalCopy.approverView(s).primary, "", "no Review step: opening the screen reviews")
        XCTAssertEqual(HomeApprovalCopy.approverView(s).secondary, "Not me")
        s = run(s, [.review(id: "r", commit: "C"), .contributed])
        XCTAssertEqual(HomeApprovalCopy.approverView(s).primary, "")
        let comparing = s.step(.revealed(commitOK: true, code: "123456", label: "Eleven on Mac", pubN: "N"))
        XCTAssertEqual(HomeApprovalCopy.approverView(comparing),
                       .init(title: "Let this Mac open your spaces?",
                             note: "Only allow it if you're setting it up right now.",
                             caption: "The Mac should show", primary: "Allow", secondary: "Not me"))
        XCTAssertEqual(HomeApprovalCopy.approverView(run(comparing, [.approve, .approved])).note,
                       "That Mac can open your spaces now.")
        let refused = s.step(.revealed(commitOK: false, code: "", label: "", pubN: ""))
        XCTAssertEqual(HomeApprovalCopy.approverView(refused).primary, "", "never an Allow for a refused reveal")
        for phase in [ApproverApproval.Phase.contributing, .revealing, .approving, .done, .declined, .expired, .failed] {
            var x = ApproverApproval()
            x.phase = phase
            XCTAssertEqual(HomeApprovalCopy.approverView(x).primary, "", "\(phase)")
        }
    }

    func testCopyNeverSaysPasskeyOrBackup() {
        var lines: [String] = [HomeApprovalCopy.startButton, HomeApprovalCopy.askAgain, HomeApprovalCopy.codesMatch,
                               HomeApprovalCopy.codesDontMatch, HomeApprovalCopy.otherWays,
                               HomeApprovalCopy.nothingAsking, HomeApprovalCopy.nothingAskingNote]
        var n = NewDeviceApproval().step(.opened(id: "r"))
        lines.append(HomeApprovalCopy.requesterLine(n, busy: false, deviceNoun: "iPhone"))
        n = n.step(.contributed(pubA: "A", nonceA: "n", code: "1"))
        for ev in [NewDeviceApproval.Event.confirmed, .failed, .declined, .expired] {
            lines.append(HomeApprovalCopy.requesterLine(n.step(ev), busy: false, deviceNoun: "iPhone"))
        }
        for phase in [ApproverApproval.Phase.idle, .contributing, .revealing, .comparing, .approving, .done,
                      .declined, .refused, .expired, .failed] {
            var x = ApproverApproval()
            x.phase = phase
            let v = HomeApprovalCopy.approverView(x)
            lines += [v.title, v.note, v.caption, v.primary, v.secondary, v.footnote]
        }
        for line in lines {
            XCTAssertFalse(line.lowercased().contains("passkey"), line)
            XCTAssertFalse(line.lowercased().contains("backup"), line)
        }
        XCTAssertEqual(HomeApprovalCopy.spoken("012345"), "Code 0 1 2 3 4 5")
    }

    // ---- the exchange, end to end in memory -------------------------------------------

    /// The drivers' sequence with an honest relay: both screens show the same
    /// code, the hand-over opens to the approver's DEK, and the new device's
    /// sealed name reaches the approver.
    func testAnHonestExchangeAgreesAndHandsOverTheDEK() throws {
        let dek = SymmetricKey(size: .bits256)
        // N opens a request: commit only.
        let privN = P256.KeyAgreement.PrivateKey(), nonceN = ApprovalRequester.random32()
        let pubN = privN.publicKey.x963Representation
        let commit = HomeApproval.commit(pubN: pubN, nonceN: nonceN).base64urlEncodedString()
        // A pins it, then contributes.
        let pinned = ApproverApproval().step(.review(id: "r", commit: commit)).step(.contributed)
        let privA = P256.KeyAgreement.PrivateKey(), nonceA = ApprovalRequester.random32()
        let pubA = privA.publicKey.x963Representation
        // N reveals with its name sealed to pubA.
        let sealedName = try HomeApproval.sealLabel("Eleven on iPhone", pubAB64: pubA.base64urlEncodedString())
        // A checks the reveal against ITS pinned copy.
        XCTAssertEqual(HomeApproval.commit(pubN: pubN, nonceN: nonceN).base64urlEncodedString(), pinned.commit)
        let codeA = HomeApproval.code(pubN: pubN, nonceN: nonceN, pubA: pubA, nonceA: nonceA)
        let codeN = HomeApproval.code(pubN: pubN, nonceN: nonceN, pubA: pubA, nonceA: nonceA)
        XCTAssertEqual(codeA, codeN)
        XCTAssertEqual(HomeApproval.openLabel(sealedName, privA: privA), "Eleven on iPhone")
        // A approves; N (after its own tap) opens the hand-over.
        let wrap = try HomeApproval.wrapForNewDevice(dek: dek, pubN: pubN, privA: privA)
        let got = try HomeApproval.openHandover(wrapB64: wrap, privN: privN, pubA: pubA)
        XCTAssertEqual(got.withUnsafeBytes { Data($0) }, dek.withUnsafeBytes { Data($0) })
    }

    /// A relay in the middle: it shows A a commitment to ITS key (before A's
    /// nonce exists) and shows N its own approver key. The codes then cover
    /// different inputs — they differ (but for a 1-in-a-million guess) — and
    /// whatever wrap the relay makes for N is refused by the sender check.
    func testARelayInTheMiddleIsCaughtByTheCodesAndTheSenderCheck() throws {
        let privN = P256.KeyAgreement.PrivateKey(), nonceN = ApprovalRequester.random32()
        let pubN = privN.publicKey.x963Representation
        // The relay's fake new device, committed toward A.
        let privM = P256.KeyAgreement.PrivateKey(), nonceM = ApprovalRequester.random32()
        let pubM = privM.publicKey.x963Representation
        let fakeCommit = HomeApproval.commit(pubN: pubM, nonceN: nonceM).base64urlEncodedString()
        // A pins the relay's commitment and contributes for real.
        let privA = P256.KeyAgreement.PrivateKey(), nonceA = ApprovalRequester.random32()
        let pubA = privA.publicKey.x963Representation
        let codeA = HomeApproval.code(pubN: pubM, nonceN: nonceM, pubA: pubA, nonceA: nonceA)
        // The relay's fake approver toward N.
        let privR = P256.KeyAgreement.PrivateKey(), nonceR = ApprovalRequester.random32()
        let pubR = privR.publicKey.x963Representation
        let codeN = HomeApproval.code(pubN: pubN, nonceN: nonceN, pubA: pubR, nonceA: nonceR)
        XCTAssertNotEqual(codeA, codeN, "a person comparing the two screens sees the mismatch")
        // A real reveal from N can't satisfy the pinned (fake) commitment.
        XCTAssertNotEqual(HomeApproval.commit(pubN: pubN, nonceN: nonceN).base64urlEncodedString(), fakeCommit)
        // Even if N were talked into it, a wrap from any key other than the
        // pubA its code covered is refused.
        let planted = try HomeApproval.wrapForNewDevice(dek: SymmetricKey(size: .bits256), pubN: pubN, privA: privR)
        XCTAssertThrowsError(try HomeApproval.openHandover(wrapB64: planted, privN: privN, pubA: pubA))
    }
}
