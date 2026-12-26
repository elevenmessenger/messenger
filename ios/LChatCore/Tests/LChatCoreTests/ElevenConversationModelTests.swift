import XCTest
@testable import LChatCore

// 🤖 The dismiss-a-labelled-ask contract (#1375), the native twin of the web's
// "every cancel fires the cancelled hook" test: waving the question off clears
// the composer pill (label + hint) AND disarms the flow's waiter, so the next
// plain message is an ordinary message — never a swallowed answer. The parked
// step re-arms on the next cold open, exactly like the web after a reload.
//
// 🤖 Plus the two onboarding-parity contracts (#1520, #1521): nothing advances
// on a write that didn't land, and a step recorded by another device re-derives
// a parked run. The event vectors these pin against are
// test/event-vectors/welcome.json.
@MainActor
final class ElevenConversationModelTests: XCTestCase {

    // A real 32-byte thread key, so the fold path can be driven with genuinely
    // encrypted blobs the way the socket delivers them.
    private let threadKeyB64 = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    // origin "" → no baseURL → api/socket are nil and every network path is a
    // quiet no-op, so the model exercises pure conversation state. Writes go
    // through postEventForTests: a model with no server would otherwise fail
    // every write, and "did the write land?" is now load-bearing.
    private func makeModel(writesSucceed: Bool = true) throws -> ElevenConversationModel {
        let instance = SavedInstance(origin: "", deviceToken: "t", screenName: "Paul",
                                     userPub: "", userPriv: "")
        let thread = ChatThread(id: "t1", kind: "self", title: "Eleven", preview: "",
                                lastAt: 0, unread: false, pinned: false, hidden: false,
                                muted: nil, members: [], threadKeyB64: threadKeyB64, avatar: nil,
                                isApp: true, appId: "setup", glyph: nil, badge: nil)
        let model = try XCTUnwrap(ElevenConversationModel(instance: instance, thread: thread,
                                                          myUserId: "u1"))
        model.postEventForTests = { _ in writesSucceed }
        return model
    }

    /// A step event encrypted the way another device's would arrive.
    private func foreignStep(_ step: String, label: String, value: String) throws -> (String, GroupKey) {
        let key = try GroupKey(base64url: threadKeyB64)
        let obj: [String: Any] = ["type": "setup.step", "step": step, "label": label, "value": value]
        return (try key.encryptData(try JSONSerialization.data(withJSONObject: obj)), key)
    }

    func testDismissClearsPillAndDisarmsPendingAnswer() async throws {
        let model = try makeModel()
        model.composerLabel = "Your name:"
        model.composerHint = "Type your name"
        var answered: [String] = []
        model.ask { answered.append($0.text) }

        model.cancelAnswer()

        XCTAssertNil(model.composerLabel, "dismiss drops the inset label")
        XCTAssertNil(model.composerHint, "dismiss drops the hint with it")
        await model.send("just a message")
        XCTAssertEqual(answered, [], "a later plain message is never a swallowed answer")
        guard case .mine(let text)? = model.rows.last?.kind else {
            return XCTFail("the plain message still lands in the transcript")
        }
        XCTAssertEqual(text, "just a message")
    }

    /// 🤖 A phrase saved on any screen reaches the conversation.
    func testHearsAPhraseMadeOnAnotherScreen() throws {
        let model = try makeModel()
        XCTAssertFalse(model.phraseSaved)
        NotificationCenter.default.post(name: HomeSync.phraseMade, object: nil)
        XCTAssertTrue(model.phraseSaved)
    }

    func testDismissWithNoWaiterStillClearsThePill() throws {
        // The web twin: cancelAnswer on an idle thread still clears the label.
        let model = try makeModel()
        model.composerLabel = "Your name:"
        model.composerHint = "Type your name"
        model.cancelAnswer()
        XCTAssertNil(model.composerLabel)
        XCTAssertNil(model.composerHint)
    }

    func testSendDeliversAnArmedAnswerAndDropsThePill() async throws {
        // The undismissed path keeps working: an armed ask consumes the send.
        let model = try makeModel()
        model.composerLabel = "Your name:"
        var answered: [String] = []
        model.ask { answered.append($0.text) }
        await model.send("Paul")
        XCTAssertEqual(answered, ["Paul"])
        XCTAssertNil(model.composerLabel, "the answered ask retires its label")
    }

    // ---- #1520: nothing advances on a write that didn't land ----------------

    func testAFailedSendDoesNotAdvanceTheFlow() async throws {
        // The reported symptom: onboarding "started the conversation over".
        // An answer the thread log never heard about must not count as one —
        // a fresh run folds the log, so it would ask the question again.
        let model = try makeModel(writesSucceed: false)
        model.composerLabel = "Your name:"
        var answered: [String] = []
        model.ask { answered.append($0.text) }

        let sent = await model.send("Adam")

        XCTAssertFalse(sent, "send reports the failure to its caller")
        XCTAssertEqual(answered, [], "an unpersisted answer never reaches the flow")
        XCTAssertTrue(model.rows.isEmpty, "its optimistic row is rolled back with it")
        XCTAssertEqual(model.composerLabel, "Your name:", "the question stays armed, ready to retry")
    }

    func testAFailedRecordLeavesTheStepUnanswered() async throws {
        let model = try makeModel(writesSucceed: false)

        let recorded = await model.persistStep(step: "name", label: "noted: you're Adam", value: "Adam")

        XCTAssertFalse(recorded)
        XCTAssertFalse(model.done("name"), "a step that never reached the log is not done")
        XCTAssertTrue(model.rows.isEmpty, "and its ✓ line is not drawn")
    }

    func testASuccessfulRecordSticks() async throws {
        let model = try makeModel()
        let recorded = await model.persistStep(step: "name", label: "noted: you're Adam", value: "Adam")
        XCTAssertTrue(recorded)
        XCTAssertTrue(model.done("name"))
        guard case .action(let label)? = model.rows.last?.kind else {
            return XCTFail("a recorded step draws its ✓ line")
        }
        XCTAssertEqual(label, "noted: you're Adam")
    }

    // ---- #1521: a foreign step re-derives a parked run -----------------------

    func testAForeignStepDisarmsTheStaleQuestion() async throws {
        // Answer the name question on your Mac while the iPhone sits parked on
        // it. Web cancels and re-derives (apps/welcome.js's `folded` hook); the
        // iPhone used to fold the line visually and stay armed, so the member's
        // NEXT sentence was filed as their name.
        let model = try makeModel()
        model.composerLabel = "Your name:"
        model.composerHint = "Type your name"
        var answered: [String] = []
        model.ask { answered.append($0.text) }

        let (blob, key) = try foreignStep("name", label: "noted: you're Adam", value: "Adam")
        model.fold(id: 42, blob: blob, key: key)

        XCTAssertTrue(model.done("name"), "the foreign step still folds into state")
        XCTAssertNil(model.composerLabel, "the stale question's pill is dropped")
        XCTAssertNil(model.composerHint)
        await model.send("what's next?")
        XCTAssertEqual(answered, [], "the next thing typed is not the old question's answer")
    }

    func testOurOwnEchoIsNotForeign() async throws {
        // The same event coming back off the socket after WE recorded it must
        // not tear down the run — both sides ledger before writing for exactly
        // this reason.
        let model = try makeModel()
        await model.persistStep(step: "name", label: "noted: you're Adam", value: "Adam")
        model.composerLabel = "Your photo:"
        var answered: [String] = []
        model.ask { answered.append($0.text) }

        let (blob, key) = try foreignStep("name", label: "noted: you're Adam", value: "Adam")
        model.fold(id: 43, blob: blob, key: key)

        XCTAssertEqual(model.composerLabel, "Your photo:", "our own echo leaves the live question alone")
        await model.send("here you go")
        XCTAssertEqual(answered, ["here you go"], "and the armed waiter still works")
    }

    // 🤖 The closing plans beat's "See the paid plans": the host's system
    // browser opens home's plans page for this space — and with no plans page
    // settled (paid / self-hosted), the verb is a quiet no-op.
    func testOpenPlansHandsThePlansPageToTheSystemBrowser() async throws {
        let model = try makeModel()
        var opened: [URL] = []
        model.openExternalURL = { opened.append($0) }

        _ = await model.verb("openPlans", args: [])
        XCTAssertEqual(opened, [], "no plans page, nothing opened")

        model.plansURL = PlanBook.plansPageURL(home: try XCTUnwrap(URL(string: "https://home.example.com")),
                                               host: "abc.11ch.at")
        _ = await model.verb("openPlans", args: [])
        XCTAssertEqual(opened.map(\.absoluteString), ["https://home.example.com/#upgrade=abc.11ch.at"])
    }

    func testHostOfMirrorsLocationHost() {
        XCTAssertEqual(ElevenConversationModel.hostOf(URL(string: "https://abc.11ch.at/")), "abc.11ch.at")
        XCTAssertEqual(ElevenConversationModel.hostOf(URL(string: "http://localhost:1747/")), "localhost:1747")
        XCTAssertEqual(ElevenConversationModel.hostOf(nil), "")
    }
}
