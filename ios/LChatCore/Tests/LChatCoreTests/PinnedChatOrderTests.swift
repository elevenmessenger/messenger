import XCTest
@testable import LChatCore

final class PinnedChatOrderTests: XCTestCase {
    func testMoveBothDirectionsAndEnds() {
        let ids = ["a", "b", "c", "d"]
        XCTAssertEqual(PinnedChatOrder.moving("a", relativeTo: "d", after: true, in: ids), ["b", "c", "d", "a"])
        XCTAssertEqual(PinnedChatOrder.moving("d", relativeTo: "a", after: false, in: ids), ["d", "a", "b", "c"])
        XCTAssertEqual(PinnedChatOrder.moving("a", relativeTo: "c", after: false, in: ids), ["b", "a", "c", "d"])
    }
    func testOutsidePinsAndNoOpAreRejected() {
        XCTAssertNil(PinnedChatOrder.moving("unpin", relativeTo: "b", after: false, in: ["a", "b"]))
        XCTAssertNil(PinnedChatOrder.moving("a", relativeTo: "unpin", after: false, in: ["a", "b"]))
        XCTAssertNil(PinnedChatOrder.moving("a", relativeTo: "a", after: true, in: ["a", "b"]))
        XCTAssertNil(PinnedChatOrder.moving("a", relativeTo: "b", after: false, in: ["a", "b"]))
    }
    func testStoredOrderWinsOverRecencyAndUnpinnedOrderStaysRecent() throws {
        func row(_ id: String, pin: Bool, rank: Int?, at: Int64) throws -> ChatThread {
            let json: [String: Any] = ["id":id,"kind":"group","title":id,"preview":"", "lastAt":at,
                "unread":false,"pinned":pin,"hidden":false,"dmClosed":false,"members":[],
                "threadKeyB64":"", "isApp":false]
            var value = try JSONDecoder().decode(ChatThread.self, from: JSONSerialization.data(withJSONObject: json))
            value.pinOrder = rank
            return value
        }
        let rows = try [row("a",pin:true,rank:0,at:1),row("b",pin:true,rank:1,at:99),
                        row("new",pin:true,rank:nil,at:100),row("x",pin:false,rank:nil,at:2),row("y",pin:false,rank:nil,at:3)]
        XCTAssertEqual(rows.reversed().sorted(by: ThreadStore.order).map(\.id), ["a","b","new","y","x"])
        let data = try JSONEncoder().encode(rows)
        XCTAssertEqual(try JSONDecoder().decode([ChatThread].self, from:data).first?.pinOrder,0)
    }
}
