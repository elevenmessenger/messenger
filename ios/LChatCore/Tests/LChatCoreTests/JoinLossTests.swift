import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 The join-loss fixes' pure pieces: the pending invite that survives a
// relaunch (PendingInviteStore over an injected backend), the paste field's
// verdicts (InviteLinkInput), and the save-state rule behind the "not saved
// to your Eleven account yet" line (HomeSaveState).

private final class MemoryBackend: PendingInviteBackend {
    var items: [String: Data] = [:]
    var failWrites = false
    func read(account: String) -> Data? { items[account] }
    func write(_ data: Data, account: String) -> Bool {
        items[account] = nil // the real backend deletes before it adds
        if failWrites { return false }
        items[account] = data
        return true
    }
    func delete(account: String) { items[account] = nil }
}

final class PendingInviteStoreTests: XCTestCase {
    private let long = "https://abc.11ch.at/join/join#e1.SECRET~Ada"
    private let short = "https://11ch.at/abc#e1.SECRET"
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var backend = MemoryBackend()
    private lazy var store = PendingInviteStore(backend: backend, now: { [unowned self] in self.clock })

    func testSaveThenLoadRoundTrips() {
        store.save(long)
        XCTAssertEqual(store.load(), long)
        let rec = try? JSONDecoder().decode(PendingInviteRecord.self,
                                            from: backend.items[PendingInviteStore.account]!)
        XCTAssertEqual(rec?.savedAt, 1_000_000, "the saved-at time rides beside the link")
    }

    func testShortLinksArePersistedToo() {
        store.save(short)
        XCTAssertEqual(store.load(), short)
    }

    func testOnlyValidInvitesAreWritten() {
        store.save("not a link")
        store.save("https://abc.11ch.at/join/join")   // no secret
        XCTAssertTrue(backend.items.isEmpty)
        XCTAssertNil(store.load())
    }

    func testExpiresAfterAnHourAndIsDeleted() {
        store.save(long)
        clock = clock.addingTimeInterval(PendingInviteStore.lifetime - 1)
        XCTAssertEqual(store.load(), long, "still offered just inside the hour")
        clock = clock.addingTimeInterval(2)
        XCTAssertNil(store.load(), "stale after an hour")
        XCTAssertTrue(backend.items.isEmpty, "a stale secret is deleted, not left lying around")
    }

    func testFutureDatedRecordIsStale() {
        XCTAssertTrue(PendingInviteStore.isStale(savedAt: 10_000, now: 10_000 - 3600))
        XCTAssertFalse(PendingInviteStore.isStale(savedAt: 10_000, now: 10_000 - 10),
                       "a few seconds of clock skew is fine")
    }

    func testResavingTheSameLinkKeepsItsTime() {
        store.save(long)
        clock = clock.addingTimeInterval(30 * 60)
        store.save(long) // a second delivery of the same tap
        clock = clock.addingTimeInterval(31 * 60)
        XCTAssertNil(store.load(), "a re-delivery doesn't extend the hour")
    }

    func testANewerLinkReplacesTheOlder() {
        store.save(long)
        store.save(short)
        XCTAssertEqual(store.load(), short)
    }

    func testClearAndClearIfLink() {
        store.save(long)
        store.clear(ifLink: short)
        XCTAssertEqual(store.load(), long, "finishing a different link leaves this one parked")
        store.clear(ifLink: long)
        XCTAssertNil(store.load())
        store.save(long)
        store.clear()
        XCTAssertNil(store.load())
    }

    func testAFailedWriteParksNothing() {
        // The Keychain backend refuses (no own-group entitlement) rather than
        // fall back to a group the extensions can read: nothing is kept, and
        // an older parked link doesn't stand in for the one that failed.
        store.save(long)
        backend.failWrites = true
        XCTAssertFalse(store.save(short))
        XCTAssertNil(store.load())
        XCTAssertTrue(backend.items.isEmpty)
    }

    func testGarbageRecordIsCleared() {
        backend.items[PendingInviteStore.account] = Data("{nope".utf8)
        XCTAssertNil(store.load())
        XCTAssertTrue(backend.items.isEmpty)
    }
}

final class InviteLinkInputTests: XCTestCase {
    func testLongForm() {
        XCTAssertEqual(InviteLinkInput.check("  https://abc.11ch.at/join/join#e1.T~Ada \n"),
                       .valid("https://abc.11ch.at/join/join#e1.T~Ada"))
        XCTAssertEqual(InviteLinkInput.check("https://family.example.com/join/join#abc123").link,
                       "https://family.example.com/join/join#abc123", "older unprefixed links still work")
    }

    func testShortForm() {
        XCTAssertEqual(InviteLinkInput.check("https://11ch.at/cnz#e1.T").link, "https://11ch.at/cnz#e1.T")
        XCTAssertEqual(InviteLinkInput.check("https://dev.11ch.at/cnz#e1.T").link, "https://dev.11ch.at/cnz#e1.T")
        XCTAssertEqual(InviteLinkInput.check("https://11ch.at/cnz"), .invalid(.missingSecret))
    }

    func testAppAddLinkIsUnwrapped() {
        let encoded = "https%3A%2F%2Fabc.11ch.at%2Fjoin%2Fjoin%23e1.T"
        XCTAssertEqual(InviteLinkInput.check("elevenmessenger://add?url=\(encoded)").link,
                       "https://abc.11ch.at/join/join#e1.T")
        XCTAssertEqual(InviteLinkInput.check("elevenmessenger://add"), .invalid(.notAnInvite))
    }

    func testMissingFragment() {
        XCTAssertEqual(InviteLinkInput.check("https://abc.11ch.at/join/join"), .invalid(.missingSecret))
        XCTAssertEqual(InviteLinkInput.check("https://abc.11ch.at/join/join#"), .invalid(.missingSecret))
        XCTAssertEqual(InviteLinkInput.check("https://abc.11ch.at/join/join#e1."), .invalid(.missingSecret))
    }

    func testOldStyle() {
        XCTAssertEqual(InviteLinkInput.check("https://h.example.com/join/x#k=legacy"), .invalid(.oldStyle))
    }

    func testGarbage() {
        XCTAssertEqual(InviteLinkInput.check(""), .empty)
        XCTAssertEqual(InviteLinkInput.check("   "), .empty)
        XCTAssertEqual(InviteLinkInput.check("hello there"), .invalid(.notAnInvite))
        XCTAssertEqual(InviteLinkInput.check("https://abc.11ch.at/l/xyz"), .invalid(.notAnInvite),
                       "a message permalink isn't an invite")
        XCTAssertEqual(InviteLinkInput.check("https://example.com/cnz#e1.T"), .invalid(.notAnInvite),
                       "a short form only on the compiled-in apexes")
        XCTAssertNil(InviteLinkInput.check("ftp://abc.11ch.at/join/join#e1.T").link)
    }

    func testEveryProblemHasALine() {
        for p in [InviteLinkProblem.notAnInvite, .missingSecret, .oldStyle] {
            let line = InviteLinkInput.message(p)
            XCTAssertFalse(line.isEmpty)
            XCTAssertFalse(line.lowercased().contains("passkey"))
            XCTAssertFalse(line.lowercased().contains("backup"))
        }
        XCTAssertTrue(InviteLinkInput.message(.notAnInvite).contains("including the part after #"))
    }

    func testNewCopyHasNoEmDashes() {
        // Paul's call: the join-loss strings are plain sentences, no dashes.
        let strings = [InviteLinkProblem.notAnInvite, .missingSecret, .oldStyle].map(InviteLinkInput.message)
            + [AddFromLinkCopy.signedInEmpty, AddFromLinkCopy.signedInLocked,
               HomeSaveCopy.notSaved, HomeSaveCopy.needsUnlock, HomeSaveCopy.saving, HomeSaveCopy.retryLabel]
        for s in strings { XCTAssertFalse(s.contains("—"), s) }
        XCTAssertEqual(AddFromLinkCopy.signedInEmpty, "Signed in. No spaces saved yet. Got an invite link? Add it here.")
        XCTAssertEqual(AddFromLinkCopy.signedInLocked, "Signed in. Unlock your spaces, or add one from an invite link.")
    }
}

final class HomeSaveStateTests: XCTestCase {
    func testOutcomes() {
        XCTAssertEqual(HomeSaveState.after(.landed), .idle)
        XCTAssertEqual(HomeSaveState.after(.nothingToWrite), .idle)
        XCTAssertEqual(HomeSaveState.after(.signedOut), .idle)
        XCTAssertEqual(HomeSaveState.after(.failed), .failed)
        XCTAssertEqual(HomeSaveState.after(.locked), .needsUnlock)
    }

    func testBehindStates() {
        XCTAssertTrue(HomeSaveState.failed.isBehind)
        XCTAssertTrue(HomeSaveState.needsUnlock.isBehind)
        XCTAssertFalse(HomeSaveState.saving.isBehind)
        XCTAssertFalse(HomeSaveState.idle.isBehind)
    }

    func testRelaunchCarriesTheLineAgainstTodaysSession() {
        XCTAssertEqual(HomeSaveState.atLaunch(wasBehind: true, sessionExists: true, sessionLocked: false), .failed)
        XCTAssertEqual(HomeSaveState.atLaunch(wasBehind: true, sessionExists: true, sessionLocked: true), .needsUnlock)
        XCTAssertEqual(HomeSaveState.atLaunch(wasBehind: true, sessionExists: false, sessionLocked: false), .idle,
                       "signed out since: nothing to be behind")
        XCTAssertEqual(HomeSaveState.atLaunch(wasBehind: false, sessionExists: true, sessionLocked: true), .idle)
    }

    func testCopyAvoidsMechanismWords() {
        for s in [HomeSaveCopy.notSaved, HomeSaveCopy.needsUnlock, HomeSaveCopy.retryLabel, HomeSaveCopy.saving] {
            XCTAssertFalse(s.lowercased().contains("backup"))
            XCTAssertFalse(s.lowercased().contains("passkey"))
        }
    }

    // ---- HomeSaveStatus across a relaunch (fresh instance, same defaults) ----

    private func freshDefaults() -> UserDefaults {
        let name = "join-loss-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private var unlocked: HomeSession {
        HomeSession(token: "t", credentialID: "", dek: SymmetricKey(size: .bits256))
    }

    @MainActor
    func testAPushKilledMidFlightRelaunchesBehind() {
        let d = freshDefaults()
        let s = unlocked
        let before = HomeSaveStatus(defaults: d, session: { s }, announce: { _ in })
        before.noteSaving()
        XCTAssertEqual(before.state, .saving)
        // …the app dies here, before the push reports.
        let after = HomeSaveStatus(defaults: d, session: { s }, announce: { _ in })
        XCTAssertNotEqual(after.state, .idle, "a save cut short must come back as not saved")
        XCTAssertEqual(after.state, .failed)
        XCTAssertTrue(after.shouldRetryAtLaunch)
        let locked = HomeSaveStatus(defaults: d, session: { HomeSession(token: "t") }, announce: { _ in })
        XCTAssertEqual(locked.state, .needsUnlock)
    }

    @MainActor
    func testALandedPushRelaunchesIdle() {
        let d = freshDefaults()
        let s = unlocked
        let before = HomeSaveStatus(defaults: d, session: { s }, announce: { _ in })
        before.noteSaving()
        before.note(.landed)
        XCTAssertEqual(HomeSaveStatus(defaults: d, session: { s }, announce: { _ in }).state, .idle)
    }

    @MainActor
    func testTheLineIsAnnouncedOnceAsItAppears() {
        let d = freshDefaults()
        let s = unlocked
        var said: [String] = []
        let status = HomeSaveStatus(defaults: d, session: { s }, announce: { said.append($0) })
        status.noteSaving()
        status.note(.failed)
        status.note(.failed) // the same line again: no repeat
        XCTAssertEqual(said, [HomeSaveCopy.notSaved])
        status.note(.landed)
        status.note(.locked)
        XCTAssertEqual(said, [HomeSaveCopy.notSaved, HomeSaveCopy.needsUnlock])
    }

    func testLockedSessionPushReportsLocked() async {
        // An Apple/email session holds no key: the push can't even start.
        let outcome = await HomeSync.pushOutcome(instances: [], session: HomeSession(token: "t"))
        XCTAssertEqual(outcome, .locked)
    }
}
