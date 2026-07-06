import Foundation
import SwiftUI

// Fetches + decrypts an encrypted image blob (an attachment photo, a profile or
// group avatar) into a PlatformImage, caching by blob id so scrolling and
// re-renders don't refetch. The generalisation of the iOS AvatarLoader (which
// folds into this when iOS adopts the native feed): GET /api/blob/<id> returns
// opaque `iv||ct||tag` bytes, opened on-device with the AES key carried in the
// AvatarSource — the instance key for a member photo, the thread key for a
// group photo or a message attachment. The server never sees a key or a pixel.
@MainActor
public final class BlobImageLoader {
    public static let shared = BlobImageLoader()

    private var cache: [String: PlatformImage] = [:]              // blobID -> decoded image
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]
    private let session = URLSession(configuration: .default)

    /// A blob already decoded in memory, if any — lets a view render it with no
    /// placeholder flash on re-render.
    public func cached(_ blobID: String) -> PlatformImage? { cache[blobID] }

    /// The decrypted image for a source, fetched + decoded once and cached.
    /// Concurrent callers for the same blob share a single fetch. Returns nil on
    /// any failure (missing blob, wrong/absent key, undecodable image); the
    /// caller keeps its placeholder.
    public func image(_ source: AvatarSource) async -> PlatformImage? {
        if let img = cache[source.blobID] { return img }
        if let task = inFlight[source.blobID] { return await task.value }

        let session = self.session
        // Detached so the fetch + AES-GCM open + image decode stay off the main
        // thread; only the cache bookkeeping below runs on the main actor.
        let task = Task.detached { () -> PlatformImage? in
            guard let url = Self.blobURL(source),
                  let (data, resp) = try? await session.data(from: url),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let key = try? GroupKey(base64url: source.keyB64),
                  let plain = try? key.decryptBytes(data),
                  let img = PlatformImage(data: plain) else { return nil }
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
