import XCTest
import Combine
@testable import LChatCore

// 🤖 Regression gates for the live fold's COST, not its result
// (RollupIncrementalTests pins the result). There's no CI and timings vary by
// machine, so nothing here reads a clock: every gate counts something
// deterministic — publishes of `messages`, whether the full rollup ran,
// whether the list was re-sorted — through the real socket path
// (_testApply: encrypted frame → off-main decrypt → main-actor fold).
//
// Two of the gates use CANARIES planted in the injected list, so they need no
// production counter:
//   • a stale derived field — row 0 wears `replyCount = 7` with no replies.
//     The full rollup (applyConverts + refreshReplyCounts) would correct it to
//     0; the fast path never touches a row it didn't change. Still 7 ⇒ no full
//     pass ran. replyCount is safe to plant: the didSet's derivations
//     (mainFeedItems, threadListItems) never read it.
//   • a scrambled prefix — rows 0 and 1 swapped out of id order. Any global
//     `list.sort` would put them back; the incremental fold appends past them.
// Both canaries deliberately break the "already rolled up and sorted"
// invariant the fold relies on — only for rows the gated operations never
// touch, so the fold's behaviour on the rest is unaffected.
//
// Each gate was proven to fail by reintroducing the old behaviour (noted on
// each test).
@MainActor
final class FoldCostGateTests: XCTestCase {
    typealias M = ChatFeedModel.Message

    private var key: GroupKey!
    private var origin = ""
    private var bag: Set<AnyCancellable> = []

    override func tearDown() async throws {
        bag.removeAll()
        if !origin.isEmpty { await MessageStore.shared.clear(instance: origin) }
        try await super.tearDown()
    }

    #if DEBUG
    // A model with a real thread key (so msg/edit frames decrypt) that is
    // never start()ed: no socket, no history pull. The origin is unique and
    // unresolvable; the store rows it mirrors are cleared in tearDown.
    private func makeModel() throws -> ChatFeedModel {
        let raw = ECIES.randomAESKey()
        key = try GroupKey(rawKey: raw)
        origin = "https://gate-\(UUID().uuidString).invalid"
        let inst = SavedInstance(origin: origin, deviceToken: "tok",
                                 screenName: "Ada", userPub: "", userPriv: "")
        let thread = ChatThread(id: "t1", kind: "dm", title: "Gate", preview: "",
                                lastAt: 0, unread: false, pinned: false, hidden: false,
                                members: [], threadKeyB64: raw.base64urlEncodedString())
        return ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
    }

    // `n` plain, already-rolled-up rows (ids 1…n) with both canaries planted.
    private func seeded(_ n: Int) -> [M] {
        var rows = (1...n).map { i in
            M(id: Int64(i), name: "n\(i % 3)", text: "m\(i)", mine: false,
              at: Int64(i), edited: false)
        }
        rows[0].replyCount = 7
        rows.swapAt(0, 1)
        return rows
    }

    private func frame(_ type: String, id: Int64, blob: String? = nil) throws -> ChatSocket.Frame {
        var obj: [String: Any] = ["type": type, "thread_id": "t1", "id": id, "created_at": id]
        if let blob { obj["blob"] = blob }
        return try JSONDecoder().decode(ChatSocket.Frame.self,
                                        from: JSONSerialization.data(withJSONObject: obj))
    }

    private func chat(_ text: String, reply: ReplyRef? = nil) -> MessagePayload {
        var p = MessagePayload()
        p.name = "Bo"
        p.uid = "bo"
        p.text = text
        p.replyTo = reply
        return p
    }

    private func blob(_ p: MessagePayload) throws -> String { try key.encryptJSON(p) }

    private func apply(_ model: ChatFeedModel, _ f: ChatSocket.Frame) async {
        model._testApply(f)
        await model._testSettle()
    }

    // Counts `messages` publishes and objectWillChange fires from here on.
    private final class Counter { var messages = 0; var willChange = 0 }
    private func count(_ model: ChatFeedModel) -> Counter {
        let c = Counter()
        model.$messages.dropFirst().sink { _ in c.messages += 1 }.store(in: &bag)
        model.objectWillChange.sink { _ in c.willChange += 1 }.store(in: &bag)
        return c
    }

    private func canaryIntact(_ model: ChatFeedModel, _ why: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let m = model.messages
        XCTAssertEqual(Array(m.prefix(2).map(\.id)), [2, 1],
                       "\(why): the list was re-sorted", file: file, line: line)
        XCTAssertEqual(m.first(where: { $0.id == 1 })?.replyCount, 7,
                       "\(why): the full rollup ran", file: file, line: line)
    }

    // The one per-fold objectWillChange budget: `messages` itself plus the
    // didSet's unconditional `feedMessages` assignment (threadListRows only
    // publishes when it changes — never for a plain row). Measured 2 on
    // 2026-10-04. A ceiling, not an equality: making feedMessages conditional
    // would be an improvement, not a failure.
    private let willChangePerFold = 2

    // K live messages into a model holding `n` rows: one publish each, no full
    // rollup, no re-sort — at n = 200 and n = 2,000 alike, so the counted work
    // per message doesn't grow with the thread. Proven red: an unconditional
    // `list.sort` in foldOptimistic's append branch (prefix came back [1, 2]),
    // and `rollup` always taking its full pass (replyCount 7 → 0).
    func testLiveMessagesCostTheSameCountedWorkAtAnyLength() async throws {
        let k = 20
        var publishes: [Int: Int] = [:]
        for n in [200, 2_000] {
            let model = try makeModel()
            model._testInject(messages: seeded(n))
            let c = count(model)
            for j in 1...k {
                let id = Int64(n + j)
                try await apply(model, frame("msg", id: id, blob: blob(chat("live \(j)"))))
            }
            XCTAssertEqual(model.messages.count, n + k, "n=\(n): every frame folded")
            XCTAssertEqual(model.messages.last?.id, Int64(n + k))
            canaryIntact(model, "n=\(n) after \(k) plain messages")
            XCTAssertEqual(c.messages, k, "n=\(n): one messages publish per live frame")
            XCTAssertLessThanOrEqual(c.willChange, k * willChangePerFold, "n=\(n)")
            publishes[n] = c.messages
            bag.removeAll()

            // Positive control: a thread reply IS a change the tallies must
            // see, so the full pass runs — and corrects the planted field.
            // (Proves the canary can go off.)
            try await apply(model, frame("msg", id: Int64(n + k + 1),
                                         blob: blob(chat("in thread", reply: ReplyRef(id: 3, thread: true)))))
            XCTAssertEqual(model.messages.first(where: { $0.id == 1 })?.replyCount, 0,
                           "n=\(n): the full rollup should have run for a thread reply")
            XCTAssertEqual(model.messages.first(where: { $0.id == 3 })?.replyCount, 1)
            await MessageStore.shared.clear(instance: origin)
        }
        XCTAssertEqual(publishes[200], publishes[2_000], "counted work must not scale with length")
    }

    // An edit publishes ONCE and runs no rollup. Proven red: the old
    // three-field write straight into model.messages[i] (text, edited, raw)
    // — reintroduced ahead of the existing write-back, it published 4.
    func testEditPublishesOnceWithoutRollup() async throws {
        let model = try makeModel()
        model._testInject(messages: seeded(200))
        let c = count(model)
        try await apply(model, frame("edit", id: 150, blob: blob(chat("edited"))))
        XCTAssertEqual(model.messages.first(where: { $0.id == 150 })?.text, "edited",
                       "the edit landed (else the count below proves nothing)")
        XCTAssertEqual(c.messages, 1)
        XCTAssertLessThanOrEqual(c.willChange, willChangePerFold)
        canaryIntact(model, "after an edit")
    }

    // A reaction publishes ONCE and runs no rollup. Proven red: writing the
    // folded tally and then the row again (a second messages[i] = m)
    // published 2.
    func testReactionPublishesOnceWithoutRollup() async throws {
        let model = try makeModel()
        model._testInject(messages: seeded(200))
        let c = count(model)
        var r = MessagePayload()
        r.type = "reaction"
        r.targetSid = 120
        r.emoji = "👍"
        r.uid = "bo"
        r.on = true
        try await apply(model, frame("msg", id: 201, blob: blob(r)))
        XCTAssertEqual(model.messages.first(where: { $0.id == 120 })?.reactions.map(\.count), [1],
                       "the reaction landed")
        XCTAssertEqual(c.messages, 1)
        XCTAssertLessThanOrEqual(c.willChange, willChangePerFold)
        canaryIntact(model, "after a reaction")
    }

    // A payload the fold ignores publishes nothing. The zero is only
    // meaningful because the renderable frame queued behind it DOES publish
    // once — proof the settle drained the lane and the ignored frame really
    // folded first. Proven red: publishing `messages = list` regardless of
    // the fold's outcome gave 1 for the ignored frame (2 in total).
    func testIgnoredPayloadPublishesNothing() async throws {
        let model = try makeModel()
        model._testInject(messages: seeded(200))
        let c = count(model)
        var ignored = MessagePayload()
        ignored.type = "nosuchapp.event"
        ignored.text = "not chat"
        try await apply(model, frame("msg", id: 201, blob: blob(ignored)))
        XCTAssertEqual(c.messages, 0, "an ignored payload must not publish")
        XCTAssertEqual(c.willChange, 0)
        XCTAssertEqual(model.messages.count, 200)
        try await apply(model, frame("msg", id: 202, blob: blob(chat("real"))))
        XCTAssertEqual(c.messages, 1, "the control frame folded — the lane was drained")
    }

    // A delete of an id we don't hold publishes nothing; deleting a plain row
    // publishes once and skips the full rollup (.removed fast path). Proven
    // red: publishing unconditionally (0 → 1 for the unknown id), and the
    // delete passing `.all` to the rollup (replyCount 7 → 0).
    func testDeletesPublishOnlyWhenARowLeaves() async throws {
        let model = try makeModel()
        model._testInject(messages: seeded(200))
        let c = count(model)
        try await apply(model, frame("delete", id: 9_999))
        XCTAssertEqual(c.messages, 0, "unknown-id delete must not publish")
        XCTAssertEqual(c.willChange, 0)
        try await apply(model, frame("delete", id: 100))
        XCTAssertNil(model.messages.first(where: { $0.id == 100 }), "the control delete landed")
        XCTAssertEqual(c.messages, 1)
        XCTAssertLessThanOrEqual(c.willChange, willChangePerFold)
        canaryIntact(model, "after deleting a plain row")
    }

    // REPORT-ONLY (skipped unless LCHAT_PERF_REPORT=1): main-thread CPU per
    // live message at three thread lengths. Not a gate — CPU time varies by
    // machine and load, and the per-publish work is still linear in the list
    // (the copy-on-write copy of `var list = messages`, insertIsInert's
    // reverse-pointer scan, mainFeedItems' threadRoots walk and
    // threadListItems' walk), so the ratio grows with n by design today.
    // What the stack removed was the sort + dictionary-building full rollup
    // on top of that. Measured 2026-10-04 (M1 Pro, release build,
    // median of 5): 75µs / 279µs / 2.8ms per message at 200 / 2,000 /
    // 20,000 rows — roughly 0.14µs per loaded row once n dominates. Debug
    // builds run ~4–10× slower. Run it to see where the floor is:
    //   env LCHAT_PERF_REPORT=1 swift test --filter FoldCostGateTests/testReportLiveFoldCPU
    // (release numbers: add `-c release -Xswiftc -enable-testing -Xswiftc -DDEBUG`
    // — the test and its seams are DEBUG-only.)
    func testReportLiveFoldCPU() async throws {
        guard ProcessInfo.processInfo.environment["LCHAT_PERF_REPORT"] == "1" else {
            throw XCTSkip("report-only; set LCHAT_PERF_REPORT=1")
        }
        func threadCPU() -> Double {
            var ts = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
            return Double(ts.tv_sec) * 1e6 + Double(ts.tv_nsec) / 1e3
        }
        let k = 50
        var lines: [String] = []
        var medianAt: [Int: Double] = [:]
        for n in [200, 2_000, 20_000] {
            var runs: [Double] = []
            for _ in 0..<5 {
                let model = try makeModel()
                var rows = seeded(n)
                rows.swapAt(0, 1) // un-scramble: this measures, it doesn't gate
                model._testInject(messages: rows)
                let blobs = try (1...k).map { try blob(chat("live \($0)")) }
                var total = 0.0
                for (j, b) in blobs.enumerated() {
                    let f = try frame("msg", id: Int64(n + j + 1), blob: b)
                    let t0 = threadCPU()
                    await apply(model, f)
                    total += threadCPU() - t0
                }
                runs.append(total / Double(k))
                await MessageStore.shared.clear(instance: origin)
            }
            let median = runs.sorted()[runs.count / 2]
            medianAt[n] = median
            lines.append("n=\(n): median \(String(format: "%.1f", median))µs main-thread CPU per message")
        }
        if let a = medianAt[200], let b = medianAt[2_000], let c = medianAt[20_000] {
            lines.append(String(format: "ratio 2k/200 = %.2f, 20k/2k = %.2f", b / a, c / b))
        }
        print("FoldCostGateTests report:\n  " + lines.joined(separator: "\n  "))
    }
    #endif
}
