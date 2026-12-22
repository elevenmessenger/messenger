import XCTest
@testable import LChatCore

// 🤖 The welcome's phrase nudge, native read (ElevenConversationModel
// .phraseNudgeDue): due only when THIS device opens the vault and nothing
// but device keys does, home lists no phrase, the vault is saved, and "Not now" hasn't
// snoozed it — the web's onlyDevicesUnlock twin.
final class PhraseNudgeTests: XCTestCase {
    private func ways(rows: [HomeDeviceRemoval.Row], hasPhrase: Bool = false, beyondDevices: Bool = false,
                      saved: Bool = true) -> HomeSync.UnlockWays {
        HomeSync.UnlockWays(rows: rows, passwordManager: [], hasPhrase: hasPhrase, phraseAdded: 0,
                            others: 0, saved: saved, unlockCount: rows.count, beyondDevices: beyondDevices)
    }
    private let me = HomeDeviceRemoval.Row(id: "me", label: "This iPhone", added: 0, current: true)
    private let other = HomeDeviceRemoval.Row(id: "other", label: "Safari on Mac", added: 0, current: false)

    private func defaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "phrase-nudge-tests-\(UUID().uuidString)")!
        return d
    }

    func testDueOnlyWhenThisDeviceIsTheOneWayIn() {
        let d = defaults()
        XCTAssertTrue(ElevenConversationModel.phraseNudgeDue(ways(rows: [me]), defaults: d))
        XCTAssertTrue(ElevenConversationModel.phraseNudgeDue(ways(rows: [me, other]), defaults: d), "still only devices")
        XCTAssertFalse(ElevenConversationModel.phraseNudgeDue(ways(rows: [other]), defaults: d), "not this device's wrap")
        XCTAssertFalse(ElevenConversationModel.phraseNudgeDue(ways(rows: [me], beyondDevices: true), defaults: d), "a key in a password manager")
        XCTAssertFalse(ElevenConversationModel.phraseNudgeDue(ways(rows: [me], hasPhrase: true), defaults: d), "home lists a phrase")
        XCTAssertFalse(ElevenConversationModel.phraseNudgeDue(ways(rows: [me], saved: false), defaults: d), "nothing saved yet")
    }

    func testNotNowSnoozesThirtyDays() {
        let d = defaults()
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        d.set(now.timeIntervalSince1970 + ElevenConversationModel.phraseNudgeSnooze,
              forKey: ElevenConversationModel.phraseNudgeSnoozeKey)
        XCTAssertEqual(ElevenConversationModel.phraseNudgeSnooze, 30 * 24 * 60 * 60)
        XCTAssertFalse(ElevenConversationModel.phraseNudgeDue(ways(rows: [me]), now: now, defaults: d))
        XCTAssertTrue(ElevenConversationModel.phraseNudgeDue(ways(rows: [me]),
            now: now.addingTimeInterval(ElevenConversationModel.phraseNudgeSnooze + 1), defaults: d))
    }
}
