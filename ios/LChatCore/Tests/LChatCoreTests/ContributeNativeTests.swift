import XCTest
@testable import LChatCore

final class ContributeNativeTests: XCTestCase {
    func testOnlyFixedAuthenticatedReadsAreAllowed() {
        XCTAssertEqual(ContributeNative.path(for: "own"), "/api/contribute")
        XCTAssertEqual(ContributeNative.path(for: "pool"), "/api/admin/contribute/offers")
        XCTAssertNil(ContributeNative.path(for: "https://example.com"))
        XCTAssertNil(ContributeNative.path(for: "decrypt"))
    }

    func testOwnOfferUsesNativeKeyAndReturnsNoCiphertext() throws {
        let keys = ECIES.generateUserKeypair()
        let sealed = try ECIES.seal(bytes: Data(#"{"details":"Can lend a van","paused":false}"#.utf8), recipientPubB64: keys.pub)
        let value = try ContributeNative.opened(["blob": sealed], operation: "own", privateKey: keys.priv)
        XCTAssertEqual((value["offer"] as? [String: Any])?["details"] as? String, "Can lend a van")
        XCTAssertNil(value["blob"])
        XCTAssertThrowsError(try ContributeNative.opened(["blob": sealed], operation: "own", privateKey: ECIES.generateUserKeypair().priv))
        XCTAssertTrue(try ContributeNative.opened(["blob": ""], operation: "own", privateKey: keys.priv)["offer"] is NSNull)
    }

    func testPoolKeepsUndecryptableRowsAndOpensAdminNotes() throws {
        let keys = ECIES.generateUserKeypair()
        let offer = try ECIES.seal(bytes: Data(#"{"details":"Groceries"}"#.utf8), recipientPubB64: keys.pub)
        let notes = try ECIES.seal(bytes: Data(#"{"notes":"Contacted"}"#.utf8), recipientPubB64: keys.pub)
        let result = try ContributeNative.opened(["offers": [
            ["member_id": "helper", "blob": offer, "notes": notes],
            ["member_id": "unavailable", "blob": "invalid", "notes": ""],
        ]], operation: "pool", privateKey: keys.priv)
        let rows = try XCTUnwrap(result["offers"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual((rows[0]["followup"] as? [String: String])?["notes"], "Contacted")
        XCTAssertNil(rows[0]["blob"])
        XCTAssertEqual(rows[1]["unavailable"] as? Bool, true)
    }
}
