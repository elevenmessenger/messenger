import Foundation
import SwiftUI

// Fetches + decrypts an encrypted image blob (an attachment photo, a profile or
// group avatar) into a PlatformImage, caching by blob id so scrolling and
// re-renders don't refetch. GET /api/blob/<id> returns opaque `iv||ct||tag`
// bytes, opened on-device with the AES key carried in the AvatarSource — the
// instance key for a member photo, the thread key for a group photo or a
// message attachment. The server never sees a key or a pixel.
//
// Everything expensive — the fetch, the AES-GCM open, and crucially the
// bitmap DECODE (decodeImageForDisplay) — runs detached, so a photo is
// render-ready before the main thread ever touches it. `maxPixel` picks the
// decode class (feedImageMaxPixel / avatarImageMaxPixel / nil for full) and
// keys the cache, so a feed thumbnail and the lightbox's full-fidelity pass
// coexist without evicting each other.
@MainActor
public final class BlobImageLoader {
    public static let shared = BlobImageLoader()

    private var cache: [String: PlatformImage] = [:]              // key -> decoded image
    private var order: [String] = []                              // LRU, oldest first
    private var totalCost = 0                                     // decoded bytes (px*4)
    private let maxCost = 96 << 20                                // ~96 MB of pixels
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]
    private let session = URLSession(configuration: .default)
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    private var pressureSource: DispatchSourceMemoryPressure?
    #endif

    private init() {
        // Under memory pressure the cache is the first thing to give back —
        // visible rows keep their own references, everything else re-decodes
        // on demand. (In an app extension the UIKit notification never fires;
        // the extension's own tight memory cap is the real limiter there.)
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                             queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.purge() }
        }
        source.resume()
        pressureSource = source
        #else
        // The raw name rather than UIApplication.didReceiveMemoryWarningNotification
        // keeps LChatCore free of app-only UIKit API (the NSE and share
        // extension link this package).
        NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.purge() }
        }
        #endif
    }

    private func purge() {
        cache.removeAll()
        order.removeAll()
        totalCost = 0
    }

    private static func key(_ blobID: String, _ maxPixel: Int?) -> String {
        maxPixel.map { "\(blobID)@\($0)" } ?? blobID
    }

    /// A blob already decoded in memory at this size class, if any — lets a
    /// view render it with no placeholder flash on re-render.
    public func cached(_ blobID: String, maxPixel: Int? = nil) -> PlatformImage? {
        if blobID == AvatarSource.elevenMarkID { return ElevenBrand.icon }
        let key = Self.key(blobID, maxPixel)
        if let img = cache[key] { touch(key); return img }
        return nil
    }

    // Cost-capped LRU, like BlobDataCache next door: an uncapped dictionary is
    // a slow-motion jetsam kill on a photo-heavy scroll-back.
    private func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private func store(_ img: PlatformImage, for key: String) {
        cache[key] = img
        touch(key)
        totalCost += Self.cost(img)
        while totalCost > maxCost, let oldest = order.first, oldest != key {
            order.removeFirst()
            if let evicted = cache.removeValue(forKey: oldest) {
                totalCost -= Self.cost(evicted)
            }
        }
    }

    // Decoded bitmap cost in PIXELS — size is in points, and a 3x image
    // counted in points under-counts 9-fold, which silently turned the 96 MB
    // cap into ~860 MB of real pixels.
    private static func cost(_ img: PlatformImage) -> Int {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let px = img.representations.first.map { $0.pixelsWide * $0.pixelsHigh }
            ?? Int(img.size.width * img.size.height)
        return px * 4
        #else
        return Int(img.size.width * img.scale * img.size.height * img.scale) * 4
        #endif
    }

    /// The decrypted image for a source, fetched + decoded once and cached.
    /// Concurrent callers for the same blob+class share a single fetch.
    /// Returns nil on any failure (missing blob, wrong/absent key, undecodable
    /// image); the caller keeps its placeholder.
    public func image(_ source: AvatarSource, maxPixel: Int? = nil) async -> PlatformImage? {
        if source.isElevenMark { return ElevenBrand.icon }
        let key = Self.key(source.blobID, maxPixel)
        if let img = cache[key] { touch(key); return img }
        if let task = inFlight[key] { return await task.value }

        let session = self.session
        let span = Perf.begin("image.load", slowMs: 1000)
        // Detached so the fetch + AES-GCM open + bitmap decode stay off the
        // main thread; only the cache bookkeeping below runs on the main actor.
        let task = Task.detached { () -> PlatformImage? in
            guard let url = source.url,
                  let (data, resp) = try? await session.data(from: url),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let groupKey = try? GroupKey(base64url: source.keyB64),
                  let plain = try? groupKey.decryptBytes(data),
                  let img = decodeImageForDisplay(plain, maxPixel: maxPixel) else { return nil }
            return img
        }
        inFlight[key] = task
        let img = await task.value
        // A nil image is a failure, not a slow load — don't record it.
        span.end(record: img != nil)
        inFlight.removeValue(forKey: key)
        if let img { store(img, for: key) }
        return img
    }
}
