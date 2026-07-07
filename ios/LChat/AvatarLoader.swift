import LChatCore
import UIKit

// Fetches + decrypts a profile/group photo blob into a UIImage for the native
// avatar circles, caching by blob id so scrolling and re-renders don't refetch.
// The native mirror of avatarFor / threadAvatarFor in web/static/chat.js: GET
// /api/blob/<id> (opaque ciphertext), then AES-GCM open with the instance key (a
// member's photo) or the thread key (a group photo). The decrypt happens
// on-device — the server never sees a key or the plaintext image.
@MainActor
final class AvatarLoader {
    static let shared = AvatarLoader()

    private var cache: [String: UIImage] = [:]              // blobID -> decoded image
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let session = URLSession(configuration: .default)

    /// A photo already decoded in memory, if any — lets a view show it with no
    /// flash back to initials on re-render.
    func cached(_ blobID: String) -> UIImage? { cache[blobID] }

    /// The decrypted photo for a source, fetched + decoded once and cached.
    /// Concurrent callers for the same blob share a single fetch. Returns nil on
    /// any failure (missing blob, wrong/absent key, undecodable image); the caller
    /// then just keeps the initials.
    func image(_ source: AvatarSource) async -> UIImage? {
        if let img = cache[source.blobID] { return img }
        if let task = inFlight[source.blobID] { return await task.value }

        let session = self.session
        // Detached so the fetch + AES-GCM open + image decode stay off the main
        // thread; only the cache bookkeeping below runs on the main actor.
        let task = Task.detached { () -> UIImage? in
            guard let url = Self.blobURL(source),
                  let (data, resp) = try? await session.data(from: url),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let key = try? GroupKey(base64url: source.keyB64),
                  let plain = try? key.decryptBytes(data),
                  let img = UIImage(data: plain) else { return nil }
            return img
        }
        inFlight[source.blobID] = task
        let img = await task.value
        inFlight.removeValue(forKey: source.blobID)
        if let img { cache[source.blobID] = img }
        return img
    }

    // /api/blob/<id>?token=… — blob ids are base64url (URL-safe), so appending
    // them as a path component needs no extra escaping. Token-gated like every
    // data endpoint, exactly as the web client fetches it.
    nonisolated private static func blobURL(_ s: AvatarSource) -> URL? {
        var comps = URLComponents(
            url: s.baseURL.appending(path: "api/blob").appending(path: s.blobID),
            resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "token", value: s.token)]
        return comps?.url
    }
}
