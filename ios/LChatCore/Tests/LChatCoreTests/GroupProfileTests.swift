import Foundation
import XCTest
@testable import LChatCore

final class GroupProfileTests: XCTestCase {
    private func api(status: Int) -> LChatAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GroupProfileProtocol.self]
        return LChatAPI(baseURL: URL(string: "https://group-profile.test/")!,
                        token: String(status), session: URLSession(configuration: config))
    }

    func testReplyTypesRequestsRequireServerSuccess() async {
        for type in GroupReplyTypes.allCases {
            for status in [200, 403, 500] {
                let saved = await api(status: status).setThreadReplyTypes(thread: "group", replyTypes: type)
                XCTAssertEqual(saved, status == 200)
            }
        }
    }

    func testReplyActionsRespectGroupPolicyInFeedAndThreadPane() {
        for type in GroupReplyTypes.allCases {
            for inThread in [false, true] {
                var actions = MessageActions(onReply: {}, onReplyInThread: {}, onReact: { _ in })
                actions.restrictReplies(to: type, inThread: inThread)
                XCTAssertEqual(actions.onReply != nil, inThread ? type.allowsThread : type.allowsQuote)
                XCTAssertEqual(actions.onReplyInThread != nil, type.allowsThread)
                XCTAssertNotNil(actions.onReact)
            }
        }
    }

    func testMissingOrFutureReplyTypesDefaultToBoth() throws {
        let server = try JSONDecoder().decode(ServerThread.self, from: Data(#"{"id":"g","kind":"group"}"#.utf8))
        XCTAssertNil(server.reply_types)
        var group = ChatThread(id: "g", kind: "group", title: "G", preview: "", lastAt: 0,
                               unread: false, pinned: false, hidden: false, members: [], threadKeyB64: "")
        XCTAssertEqual(group.allowedReplyTypes, .both)
        group.replyTypes = "future"
        XCTAssertEqual(group.allowedReplyTypes, .both)
        group.replyTypes = "thread"
        XCTAssertEqual(group.allowedReplyTypes, .thread)
    }

    func testGroupWritesRejectServerErrors() async {
        for status in [400, 403, 500] {
            let client = api(status: status)
            let name = await client.setThreadName(thread: "group", nameBlob: "")
            let photo = await client.setThreadAvatar(thread: "group", blobID: "encrypted-photo")
            let open = await client.setThreadVisibility(thread: "group", open: true,
                                                       openKey: "wrapped-key", openTier: nil)
            let autoJoin = await client.setThreadDefaultJoin(thread: "group", enabled: true)
            XCTAssertFalse(name)
            XCTAssertFalse(photo)
            XCTAssertFalse(open)
            XCTAssertFalse(autoJoin)
        }
    }

    func testRemovingGroupPhotoSendsEmptyBlobAndRequiresSuccess() async {
        for status in [200, 403, 500] {
            let removed = await api(status: status).setThreadAvatar(thread: "clear-photo", blobID: "")
            XCTAssertEqual(removed, status == 200)
        }
    }

    func testLeaveRequiresServerSuccess() async {
        let success = await api(status: 200).leaveThread(thread: "group")
        let denied = await api(status: 403).leaveThread(thread: "group")
        let failure = await api(status: 500).leaveThread(thread: "group")
        XCTAssertTrue(success)
        XCTAssertFalse(denied)
        XCTAssertFalse(failure)
    }

    func testFirstOpenReopenAndClosePayloads() async {
        let client = api(status: 200)
        let first = await client.setThreadVisibility(thread: "first", open: true,
                                                     openKey: "wrapped-key", openTier: nil)
        let reopen = await client.setThreadVisibility(thread: "reopen", open: true,
                                                      openKey: nil, openTier: "level-1")
        let close = await client.setThreadVisibility(thread: "close", open: false,
                                                     openKey: nil, openTier: "level-1")
        XCTAssertTrue(first)
        XCTAssertTrue(reopen)
        XCTAssertTrue(close)
    }

    func testGroupMetadataDecodesAndOldServerRowsStillWork() throws {
        let json = #"{"id":"g","kind":"group","visibility":"open","open_key":"sealed","open_tier":"level-1","default_join":true}"#
        let row = try JSONDecoder().decode(ServerThread.self, from: Data(json.utf8))
        XCTAssertEqual(row.visibility, "open")
        XCTAssertEqual(row.open_key, "sealed")
        XCTAssertEqual(row.open_tier, "level-1")
        XCTAssertEqual(row.default_join, true)
        let old = try JSONDecoder().decode(ServerThread.self, from: Data(#"{"id":"g","kind":"group"}"#.utf8))
        XCTAssertNil(old.default_join)
    }
}

private final class GroupProfileProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        XCTAssertEqual(request.httpMethod, "POST")
        switch request.url!.path {
        case "/api/threads/group/reply-types":
            XCTAssertNotNil(GroupReplyTypes(rawValue: body["reply_types"] as? String ?? ""))
        case "/api/threads/clear-photo/avatar":
            XCTAssertEqual(body["blob_id"] as? String, "")
        case "/api/threads/first/visibility":
            XCTAssertEqual(body["visibility"] as? String, "open")
            XCTAssertEqual(body["open_key"] as? String, "wrapped-key")
            XCTAssertNil(body["open_tier"])
        case "/api/threads/reopen/visibility":
            XCTAssertEqual(body["visibility"] as? String, "open")
            XCTAssertEqual(body["open_tier"] as? String, "level-1")
            XCTAssertNil(body["open_key"], "Reopening must preserve the stored key")
        case "/api/threads/close/visibility":
            XCTAssertEqual(body["visibility"] as? String, "invite")
            XCTAssertNil(body["open_key"])
            XCTAssertNil(body["open_tier"])
        default: break
        }
        let status = Int(body["token"] as? String ?? "") ?? 500
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
