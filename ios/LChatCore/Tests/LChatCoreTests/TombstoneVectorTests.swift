import XCTest
@testable import LChatCore

// 🤖 The stored-tombstone contract (#581/#582), pinned by the tombstone_delete
// vector (canonical copy: test/event-vectors/chat.json — this fixture mirrors
// it, like the other *-vector.json files). A history/catch-up row carrying
// tombstone_of must evict that message exactly as the live "delete" frame
// does; old rows without the field decode unchanged.
final class TombstoneVectorTests: XCTestCase {
    private struct Vector: Codable {
        let name: String
        let server_message: ServerMessage
        let expected_fold_event: Fold
        struct Fold: Codable {
            let type: String
            let msgId: Int64
        }
    }

    private func loadVector() throws -> Vector {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/tombstone-vector", withExtension: "json"),
                                "tombstone-vector.json missing from test fixtures")
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    func testTombstoneRowDecodes() throws {
        let v = try loadVector()
        XCTAssertEqual(v.expected_fold_event.type, "chat.delete")
        let row = v.server_message
        XCTAssertEqual(row.tombstone_of, v.expected_fold_event.msgId, "the tombstone names the id to drop")
        XCTAssertEqual(row.blob, "", "tombstones carry no ciphertext")
        XCTAssertGreaterThan(row.id, row.tombstone_of ?? 0,
                             "tombstone ids are fresh — above every client's forward watermark")
    }

    func testEvictionsMatchTheVector() throws {
        let v = try loadVector()
        // A page mixing an ordinary row with the tombstone: only the
        // tombstone's target is evicted; plain rows are untouched.
        let plain = ServerMessage(id: 12344, created_at: 1751899999, blob: "ciphertext", edited_at: nil, tombstone_of: nil)
        let evict = ChatFeedModel.tombstoneEvictions([plain, v.server_message])
        XCTAssertEqual(evict, [v.expected_fold_event.msgId])
    }

    func testLegacyRowsWithoutTheFieldDecode() throws {
        // Pre-#581 servers (and non-tombstone rows) omit the field entirely.
        let json = #"{"id": 7, "created_at": 1700000000, "blob": "abc"}"#
        let row = try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
        XCTAssertNil(row.tombstone_of)
        XCTAssertTrue(ChatFeedModel.tombstoneEvictions([row]).isEmpty)
    }
}
