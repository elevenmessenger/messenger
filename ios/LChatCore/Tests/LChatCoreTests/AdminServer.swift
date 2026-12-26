import Foundation

// 🤖 The space, as far as Admin can tell. Whatever isn't in `gets` fails.
// AdminModelTests, AdminReportTests, AdminLinkTests, AdminSpaceTests, AdminAppTests and AdminLevelTests ask it things.
final class AdminServer: URLProtocol {
    nonisolated(unsafe) static var gets: [String: Any] = [:]
    nonisolated(unsafe) static var status: [String: Int] = [:]
    nonisolated(unsafe) static var refuse: [String: String] = [:]
    nonisolated(unsafe) static var posts: [(path: String, body: [String: Any])] = []
    nonisolated(unsafe) static var asks = 0
    /// Taken, but the answer never comes back.
    nonisolated(unsafe) static var silent: Set<String> = []
    /// What a POST is answered with, when it's more than "ok".
    nonisolated(unsafe) static var replies: [String: Any] = [:]
    /// What a change does here, and the status it's answered with. The path of one that isn't a POST starts with what it is: "DELETE ".
    nonisolated(unsafe) static var does: ((_ path: String, _ body: [String: Any], _ raw: Data, _ url: URL) -> Int?)?
    static func reset() { (gets, status, refuse, posts, asks, silent, replies, does) = ([:], [:], [:], [], 0, [], [:], nil) }
    static func all(_ path: String) -> [[String: Any]] { posts.filter { $0.path == path }.map(\.body) }
    static func sent(_ path: String) -> [String: Any]? { posts.last { $0.path == path }?.body }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let method = request.httpMethod ?? "GET", change = method != "GET"
        let path = (change && method != "POST" ? method + " " : "") + request.url!.path
        var type: [String: String]?
        var code = Self.status[path] ?? 200, reply: Any = ["ok": true]
        if change {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(contentsOf: buffer[..<n]) }
                stream.close()
            }
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            Self.posts.append((path, body))
            if Self.silent.contains(path) {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            if code == 200, let did = Self.does?(path, body, data, request.url!) { code = did }
            if let more = Self.replies[path] { reply = more }
            if let why = Self.refuse[path] { (code, reply) = (409, ["error": why]) }
        } else {
            Self.asks += 1
            if let photo = Self.gets[path] as? (Data, String) { (reply, type) = (photo.0, ["Content-Type": photo.1]) }
            else if let got = Self.gets[path] { reply = got } else if code == 200 { code = 500 }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: type)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply as? Data ?? (try! JSONSerialization.data(withJSONObject: reply)))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
