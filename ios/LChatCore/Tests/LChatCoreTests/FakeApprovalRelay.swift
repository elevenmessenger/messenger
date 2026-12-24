import CryptoKit
import Foundation
@testable import LChatCore

/// 🤖 home/approvals.go for one approver: the waiting list, and a new device
/// that answers as soon as this one joins. An ended request is a 404. Also in
/// the Mac's ApprovalWindowTests (project.yml).
final class FakeApprovalRelay: URLProtocol, @unchecked Sendable {
    private struct Request { let pub: Data, nonce: Data, label: String, created: Int, wrong: Bool; var sealed: String? }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String: Request] = [:]
    nonisolated(unsafe) private static var asked = 0
    nonisolated(unsafe) private static var held = false

    nonisolated(unsafe) private static var vault = Data()

    /// `vault`: the account's saved list, which Allow checks its key against.
    static func reset(vault: Data = Data()) { lock.withLock { requests = [:]; held = false; self.vault = vault } }
    /// `wrong`: what it shows later isn't what it first said it would.
    static func ask(_ id: String, label: String = "", wrong: Bool = false) {
        lock.withLock {
            asked += 1
            requests[id] = Request(pub: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
                                   nonce: ApprovalRequester.random32(), label: label, created: asked, wrong: wrong)
        }
    }
    static func end(_ id: String) { _ = lock.withLock { requests.removeValue(forKey: id) } }
    /// The new device hasn't answered yet: no code.
    static var slow: Bool {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    private static func answer(_ method: String, _ path: [String], _ body: [String: String]) -> (Int, [String: Any]) {
        lock.withLock {
            guard let id = path.first else {
                return (200, ["approvals": requests.filter { $0.value.sealed == nil }.map { id, r in
                    ["id": id, "state": "waiting", "created": r.created,
                     "commit": HomeApproval.commit(pubN: r.pub, nonceN: r.wrong ? r.pub : r.nonce).base64urlEncodedString()] as [String: Any]
                }])
            }
            guard let r = requests[id] else { return (404, [:]) }
            if path.last == "contribute" {
                requests[id]?.sealed = (try? HomeApproval.sealLabel(r.label, pubAB64: body["pub"] ?? "")) ?? ""
                return (200, [:])
            }
            if method == "DELETE" { requests[id] = nil; return (200, [:]) }
            if held { return (200, ["state": "contributed"]) }
            return (200, ["state": "revealed", "label": r.sealed ?? "", "pub_n": r.pub.base64urlEncodedString(),
                          "nonce_n": r.nonce.base64urlEncodedString()])
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "approvals.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var sent = request.httpBody ?? Data()
        if let stream = request.httpBodyStream { // URLSession hands a protocol the body as a stream
            stream.open()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&chunk, maxLength: chunk.count), n > 0 { sent.append(contentsOf: chunk[..<n]) }
            stream.close()
        }
        if request.url!.path == "/api/blob" { return reply(200, Self.lock.withLock { Self.vault }) }
        let path = request.url!.pathComponents.drop { $0 != "approvals" }.dropFirst()
        let (status, body) = Self.answer(request.httpMethod ?? "GET", Array(path),
                                         (try? JSONDecoder().decode([String: String].self, from: sent)) ?? [:])
        reply(status, try! JSONSerialization.data(withJSONObject: body))
    }
    private func reply(_ status: Int, _ body: Data) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
