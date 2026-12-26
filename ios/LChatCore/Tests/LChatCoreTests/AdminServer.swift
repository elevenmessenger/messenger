import Foundation

// 🤖 The space, as far as Admin can tell. Whatever isn't in `gets` fails.
// AdminModelTests, AdminReportTests and AdminLinkTests ask it things.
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
    static func reset() { (gets, status, refuse, posts, asks, silent, replies) = ([:], [:], [:], [], 0, [], [:]) }
    static func all(_ path: String) -> [[String: Any]] { posts.filter { $0.path == path }.map(\.body) }
    static func sent(_ path: String) -> [String: Any]? { posts.last { $0.path == path }?.body }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        var code = Self.status[path] ?? 200, reply: Any = ["ok": true]
        if request.httpMethod == "POST" {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(contentsOf: buffer[..<n]) }
                stream.close()
            }
            Self.posts.append((path, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]))
            if Self.silent.contains(path) {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            if let more = Self.replies[path] { reply = more }
            if let why = Self.refuse[path] { (code, reply) = (409, ["error": why]) }
        } else {
            Self.asks += 1
            if let got = Self.gets[path] { reply = got } else if code == 200 { code = 500 }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
