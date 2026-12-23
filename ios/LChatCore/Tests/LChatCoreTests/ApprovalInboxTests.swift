import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 The approving device's inbox (ApprovalInbox) against a stand-in for
// home/approvals.go: putting the screen away is not an answer, and must not
// stop the app noticing the next request. The rules of the exchange itself
// are in ApprovalFlowTests.
@MainActor
final class ApprovalInboxTests: XCTestCase {
    override func setUp() async throws {
        FakeApprovalRelay.reset()
        URLProtocol.registerClass(FakeApprovalRelay.self)
    }
    override func tearDown() async throws { URLProtocol.unregisterClass(FakeApprovalRelay.self) }

    private func inbox() -> ApprovalInbox {
        ApprovalInbox(client: HomeClient(base: URL(string: "https://approvals.test")!),
                      approver: { "token" }, watchEvery: .milliseconds(20), allowAfter: .milliseconds(150))
    }

    private func until(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<200 where !ok() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ok(), what)
    }

    /// The screen came up by itself and is showing the first request's code.
    private func comparing() async throws -> ApprovalInbox {
        let inbox = inbox()
        FakeApprovalRelay.ask("one")
        await inbox.checkInbox()
        XCTAssertTrue(inbox.showing, "a new request brings the screen up")
        await inbox.review()
        try await until("the code is up") { inbox.state.phase == .comparing }
        return inbox
    }

    func testClosedWithACodeUpItStillNoticesTheNextRequest() async throws {
        let inbox = try await comparing()
        inbox.close()
        XCTAssertTrue(inbox.hasRequest, "closing is not an answer: the menu still leads back to it")
        XCTAssertEqual(inbox.state.phase, .comparing)

        FakeApprovalRelay.end("one") // withdrawn, or its ten minutes ran out
        try await until("nothing is asking any more") { !inbox.hasRequest }
        XCTAssertFalse(inbox.showing, "a request that ended by itself brings nothing up")

        FakeApprovalRelay.ask("two")
        await inbox.checkInbox()
        XCTAssertEqual(inbox.pending?.id, "two")
        XCTAssertTrue(inbox.showing, "the next request brings the screen up")
    }

    func testAnOpenScreenStillSaysTheRequestIsGone() async throws {
        let inbox = try await comparing()
        FakeApprovalRelay.end("one")
        try await until("it says so") { inbox.state.phase == .expired }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(inbox.state.phase, .expired, "and keeps saying it until it's closed")
        XCTAssertTrue(inbox.showing)
        inbox.close()
        XCTAssertFalse(inbox.hasRequest)
    }

    func testClosedAndReopenedItIsTheSameCode() async throws {
        let inbox = try await comparing()
        let code = inbox.state.code
        inbox.close()
        try await Task.sleep(for: .milliseconds(100))
        inbox.showing = true
        XCTAssertEqual(inbox.state.phase, .comparing)
        XCTAssertEqual(inbox.state.code, code)
    }

    // ---- the device asked again while its code was up ----

    func testAskedAgainWithACodeUpItOffersTheNewCode() async throws {
        let inbox = try await comparing()
        FakeApprovalRelay.end("one")
        try await until("it says the old one is gone") { inbox.state.phase == .expired }
        XCTAssertNil(inbox.newer)
        XCTAssertEqual(HomeApprovalCopy.approverView(inbox.state).primary, "")

        FakeApprovalRelay.ask("two")
        try await until("and that the device asked again") { inbox.newer?.id == "two" }
        XCTAssertEqual(inbox.state.phase, .expired, "nothing changes under the person's hand")
        let v = HomeApprovalCopy.approverView(inbox.state, askedAgain: true)
        XCTAssertEqual([v.title, v.note, v.primary, v.secondary],
                       ["That request is no longer open.", "The device asked again.", "Show the new code", "Close"])

        inbox.showNewer()
        XCTAssertEqual(inbox.pending?.id, "two")
        await inbox.review() // what the open screen does with a pending request
        try await until("the new code is up") { inbox.state.phase == .comparing }
        XCTAssertEqual(inbox.state.id, "two")
        XCTAssertNil(inbox.newer)
    }

    func testClosingInsteadLeavesTheNewRequestWaiting() async throws {
        let inbox = try await comparing()
        FakeApprovalRelay.end("one")
        FakeApprovalRelay.ask("two")
        try await until("it offers the newer one") { inbox.newer != nil }
        inbox.close()
        try await until("the menu's dot is for the new one") { inbox.pending?.id == "two" }
        XCTAssertFalse(inbox.showing, "and nothing pops up: they just closed it")
    }

    // ---- Allow waits a moment ----

    func testAllowDoesNotCountTheMomentTheCodeAppears() async throws {
        let inbox = try await comparing()
        await inbox.approve()
        XCTAssertEqual(inbox.state.phase, .comparing, "a tap already on its way")
        try await Task.sleep(for: .milliseconds(200))
        inbox.codeAppeared() // the screen was put away and has just come back
        await inbox.approve()
        XCTAssertEqual(inbox.state.phase, .comparing, "coming back to the code starts the wait again")
    }

    func testAScreenThatDoesNotRaiseItselfStillSaysSomethingIsAsking() async throws {
        let inbox = inbox()
        var said: [String] = []
        inbox.raisesItself = { false }
        inbox.onNewRequest = { said.append($0) }
        FakeApprovalRelay.ask("one")
        await inbox.checkInbox()
        XCTAssertFalse(inbox.showing)
        XCTAssertTrue(inbox.hasRequest)
        XCTAssertEqual(said, ["one"])
    }

    func testWhatVoiceOverSaysAsTheMacWindowChanges() {
        var s = ApproverApproval()
        XCTAssertEqual(HomeApprovalCopy.announcement(s), "A device wants to open your spaces")
        s = s.step(.review(id: "x", commit: "c")).step(.contributed)
        XCTAssertEqual(HomeApprovalCopy.announcement(s), "A device wants to open your spaces", "once, not per step")
        s = s.step(.revealed(commitOK: true, code: "482915", label: "Eleven on iPhone", pubN: "p"))
        XCTAssertEqual(HomeApprovalCopy.announcement(s), "Code 4 8 2 9 1 5")
        XCTAssertEqual(HomeApprovalCopy.announcement(s.step(.approve)), "")
        XCTAssertEqual(HomeApprovalCopy.announcement(s.step(.approve).step(.approved)), "Done. That iPhone can open your spaces now.")
        XCTAssertEqual(HomeApprovalCopy.announcement(s.step(.expired)), "That request is no longer open.")
    }
}
