// 🤖 A dismissed "this isn't the key they set up with" warning covers the key
// it was about and no other, and dismissals are forgotten oldest first. The
// web's twin: test/integrity.test.mjs.

import XCTest
@testable import LChatCore

@MainActor
final class DismissedKeyTests: XCTestCase {
    private final class MemStore: IntegrityStore {
        var data: Data?
        func loadIntegrity() -> Data? { data }
        func saveIntegrity(_ d: Data) { data = d }
        var state: IntegrityState {
            get { try! JSONDecoder().decode(IntegrityState.self, from: data ?? Data("{}".utf8)) }
            set { data = try! JSONEncoder().encode(newValue) }
        }
    }
    private let kind = "key-substitution"

    /// What the apps stored when a warning was for the person alone.
    private func olderWarning(_ uid: String, dismissed: Bool) -> MemStore {
        let store = MemStore()
        var s = IntegrityState()
        let a = CkptAlert(kind: kind, seqTo: nil, id: IntegrityMonitor.personID(uid), at: 1)
        s.alerts = [a]
        s.acked = dismissed ? [a.key] : []
        store.state = s
        return store
    }

    func testADismissalCoversOnlyThatKey() {
        let store = MemStore(), m = IntegrityMonitor(store: store)
        m.keyChecked(uid: "ben", publicKey: "K1", ok: false)
        XCTAssertEqual(m.unresolved.count, 1)
        m.keyChecked(uid: "ben", publicKey: "K1", ok: false)
        XCTAssertEqual(m.unresolved.count, 1, "the same key checked again adds nothing")
        m.acknowledge()
        m.keyChecked(uid: "ben", publicKey: "K1", ok: false)
        XCTAssertEqual(m.unresolved.count, 0, "still dismissed")
        m.keyChecked(uid: "ben", publicKey: "K2", ok: false)
        XCTAssertEqual(m.unresolved.count, 1, "another key is another warning")
        XCTAssertEqual(IntegrityMonitor(store: store).unresolved.count, 1, "and it's kept")
    }

    func testAnOlderDismissalIsTiedToTheKeyPublishedNow() {
        for passes in [true, false] {
            let store = olderWarning("ben", dismissed: true), m = IntegrityMonitor(store: store)
            m.keyChecked(uid: "ben", publicKey: "K1", ok: passes)
            XCTAssertEqual(m.unresolved.count, 0, "the update raises nothing by itself")
            XCTAssertEqual(store.state.alerts.count, 1)
            m.keyChecked(uid: "ben", publicKey: "K2", ok: false)
            XCTAssertEqual(m.unresolved.count, 1, "a different key after that does")
        }
    }

    /// The warning itself may have made way for newer ones; its dismissal stays.
    func testAnOlderDismissalWithoutItsWarning() {
        let store = olderWarning("ben", dismissed: true)
        store.state.alerts = []
        let m = IntegrityMonitor(store: store)
        m.keyChecked(uid: "ben", publicKey: "K1", ok: false)
        XCTAssertEqual(m.unresolved.count, 0)
        m.keyChecked(uid: "ben", publicKey: "K2", ok: false)
        XCTAssertEqual(m.unresolved.count, 1)
    }

    func testAnOlderWarningStillUpShowsOnce() {
        let m = IntegrityMonitor(store: olderWarning("ben", dismissed: false))
        m.keyChecked(uid: "ben", publicKey: "K1", ok: false)
        XCTAssertEqual(m.unresolved.count, 1)
        m.keyChecked(uid: "ann", publicKey: "K1", ok: false)
        XCTAssertEqual(m.unresolved.count, 2, "somebody else's is their own")
    }

    func testTheNewestFortyDismissalsAreKept() {
        let store = MemStore(), m = IntegrityMonitor(store: store)
        for i in 1...60 {
            m.recordAlert(kind: "bad-proof", key: Int64(i))
            m.acknowledge()
        }
        XCTAssertEqual(store.state.acked, (21...60).map { "bad-proof:\($0)" })
    }

    /// Lists kept so far are in no order. They stay as they are, and whatever
    /// is dismissed now goes last, so it's never what's dropped.
    func testAListAlreadyOutOfOrder() {
        let store = MemStore()
        let mixed = (1...40).map { "bad-proof:\($0 * 7 % 41)" }
        var s = IntegrityState()
        s.acked = mixed
        s.alerts = [CkptAlert(kind: "bad-proof", seqTo: nil, id: 7, at: 1)] // mixed.first
        store.state = s
        let m = IntegrityMonitor(store: store)
        XCTAssertEqual(m.unresolved.count, 0)
        m.recordAlert(kind: "bad-proof", key: 99)
        XCTAssertEqual(m.unresolved.count, 1)
        m.acknowledge()
        XCTAssertEqual(m.unresolved.count, 0, "Dismiss clears everything showing")
        XCTAssertEqual(store.state.acked, Array(mixed.dropFirst(2)) + ["bad-proof:7", "bad-proof:99"])
    }
}
