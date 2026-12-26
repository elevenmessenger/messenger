import XCTest
@testable import LChatCore

// 🤖 The live Eleven agent with no photo wears the brand mark everywhere an
// avatar shows (web parity: avatars.js avatarFor). It rides as a built-in
// AvatarSource that BlobImageLoader resolves locally, never a network fetch.
final class ElevenMarkAvatarTests: XCTestCase {
    private func entry(_ label: String, agent: Bool?, avatar: String? = nil) -> RosterEntry {
        RosterEntry(user_id: "u", label: label, label_blob: nil, public_key: "k", avatar: avatar, is_agent: agent)
    }

    func testOnlyAnAgentNamedElevenWithoutAPhotoWearsTheMark() {
        XCTAssertTrue(entry("Eleven", agent: true).wearsElevenMark)
        XCTAssertTrue(entry("eleven", agent: true, avatar: "").wearsElevenMark)
        XCTAssertFalse(entry("Eleven", agent: true, avatar: "blob").wearsElevenMark, "a custom photo wins")
        XCTAssertFalse(entry("Eleven", agent: nil).wearsElevenMark, "a person named Eleven keeps their initial")
        XCTAssertFalse(entry("Claude", agent: true).wearsElevenMark)
        XCTAssertFalse(entry("Eleven Bot", agent: true).wearsElevenMark)
    }

    func testTheMarkNeverBecomesABlobFetch() {
        let mark = AvatarSource.elevenMark(baseURL: URL(string: "https://team.11ch.at")!)
        XCTAssertTrue(mark.isElevenMark)
        XCTAssertNil(mark.url)
    }

    @MainActor
    func testLoaderResolvesTheMarkLocally() async throws {
        let icon = try XCTUnwrap(ElevenBrand.icon)
        let mark = AvatarSource.elevenMark(baseURL: URL(string: "http://192.0.2.1")!)
        XCTAssertTrue(BlobImageLoader.shared.cached(mark.blobID) === icon)
        let loaded = await BlobImageLoader.shared.image(mark)
        XCTAssertTrue(loaded === icon)
    }

    func testNotificationCacheStoresTheMarkWithoutFetching() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("eleven-mark-\(UUID().uuidString)", isDirectory: true)
        SharedAvatarCache.directoryOverride = dir
        defer {
            SharedAvatarCache.directoryOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }
        let mark = AvatarSource.elevenMark(baseURL: URL(string: "http://192.0.2.1")!)
        await SharedAvatarCache.sync(origin: "o", avatars: [("eleven", mark)])
        XCTAssertNotNil(SharedAvatarCache.imageData(origin: "o", uid: "eleven"))
    }
}
