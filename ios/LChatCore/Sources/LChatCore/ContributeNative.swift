import Foundation
import WebKit

/// Contribute reads only its own server endpoints. The webview supplies neither
/// ciphertext nor a URL: this is not a general private-key decryption oracle.
public enum ContributeNative {
    public static func path(for operation: String) -> String? {
        switch operation {
        case "own": return "/api/contribute"
        case "pool": return "/api/admin/contribute/offers"
        default: return nil
        }
    }

    public static func opened(_ value: [String: Any], operation: String, privateKey: String) throws -> [String: Any] {
        func open(_ blob: String) throws -> Any {
            try JSONSerialization.jsonObject(with: ECIES.open(sealedB64: blob, privPkcs8B64: privateKey))
        }
        if operation == "own" {
            let blob = value["blob"] as? String ?? ""
            return ["offer": blob.isEmpty ? NSNull() : try open(blob)]
        }
        guard operation == "pool", let rows = value["offers"] as? [[String: String]] else {
            throw URLError(.cannotParseResponse)
        }
        let offers: [[String: Any]] = rows.map { row in
            var result: [String: Any] = ["member_id": row["member_id"] ?? ""]
            do {
                result["offer"] = try open(row["blob"] ?? "")
                let notes = row["notes"] ?? ""
                result["followup"] = notes.isEmpty ? [:] : try open(notes)
            } catch { result["unavailable"] = true }
            return result
        }
        return ["offers": offers]
    }

    @MainActor
    public static func handle(_ body: [String: Any], message: WKScriptMessage, instance: SavedInstance?) -> Bool {
        guard let request = body["contributeRead"] as? [String: String] else { return false }
        guard let instance, let web = message.webView, message.frameInfo.isMainFrame,
              let page = message.frameInfo.request.url,
              let origin = URL(string: instance.origin),
              page.scheme == origin.scheme, page.host == origin.host, page.port == origin.port,
              let id = request["id"], id.count <= 80,
              let operation = request["operation"], let path = path(for: operation) else { return true }
        Task { @MainActor in
            var result: [String: Any]
            do {
                var url = URLComponents(url: origin.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
                url.queryItems = [URLQueryItem(name: "token", value: instance.deviceToken)]
                let (data, response) = try await URLSession.shared.data(from: url.url!)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw URLError(.badServerResponse)
                }
                result = try opened(value, operation: operation, privateKey: instance.userPriv)
            } catch { result = ["error": "Couldn’t load Contribute. Check your connection and try again."] }
            // The originating page may have been reloaded while the read ran.
            guard web.url?.host == origin.host, web.url?.scheme == origin.scheme,
                  web.url?.port == origin.port else { return }
            _ = try? await web.callAsyncJavaScript("window.contributeNativeReply?.(id, result)",
                arguments: ["id": id, "result": result], in: nil, contentWorld: .page)
        }
        return true
    }
}

public extension Notification.Name {
    static let lchatOpenContributionDestination = Notification.Name("lchatOpenContributionDestination")
}
