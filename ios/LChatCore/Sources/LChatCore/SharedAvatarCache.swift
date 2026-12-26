import CryptoKit
import Foundation

// Decrypted, downscaled profile photos shared with the notification extension:
// the NSE has no member roster, no instance key and a ~30s budget, so it can't
// fetch-and-decrypt a sender's photo itself. Instead the app parks a small
// plaintext thumbnail here (App Group container, on-device, OS-protected —
// exactly like the messages MessageStore files next door) whenever a
// ThreadStore refreshes, and the extension just reads bytes to hand
// INSendMessageIntent a sender image. The companion of SharedThreadKeys: keys
// in the keychain, faces in the group container.
public enum SharedAvatarCache {
    // Thumbnails only need to fill the ~55pt notification circle; 256px covers
    // 3x displays and keeps every file a few KB.
    static let thumbMaxDim = 256.0

    private static let appGroupID = "group.com.elevenmessenger.messenger"

    /// Test seam: points the cache at a temp directory instead of the group
    /// container.
    static var directoryOverride: URL?

    static func directory() -> URL {
        if let directoryOverride { return directoryOverride }
        let fm = FileManager.default
        // Same fallback shape as MessageStore: ad-hoc dev signing can't mint
        // the group entitlement, so each process keeps a private cache (the
        // extension then just shows the initials-free banner it always has).
        let base = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            ?? (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory()))
                .appendingPathComponent("lchat", isDirectory: true)
        return base.appendingPathComponent("avatars", isDirectory: true)
    }

    // One member = one thumbnail + one sidecar recording which encrypted blob
    // it came from (so a refresh only refetches when the photo changed). The
    // filename hashes origin|uid — filesystem-safe, and two instances' members
    // can never collide.
    static func fileStem(origin: String, uid: String) -> String {
        let digest = SHA256.hash(data: Data("\(origin)|\(uid)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    private static func thumbURL(_ dir: URL, origin: String, uid: String) -> URL {
        dir.appendingPathComponent(fileStem(origin: origin, uid: uid) + ".jpg")
    }
    private static func sourceURL(_ dir: URL, origin: String, uid: String) -> URL {
        dir.appendingPathComponent(fileStem(origin: origin, uid: uid) + ".src")
    }

    /// The cached thumbnail's JPEG bytes for a member, or nil — the extension's
    /// read side. Never fetches.
    public static func imageData(origin: String, uid: String) -> Data? {
        try? Data(contentsOf: thumbURL(directory(), origin: origin, uid: uid))
    }

    /// Bring the cache in line with a roster: fetch + decrypt + downscale any
    /// member photo that's new or changed, drop entries for members whose photo
    /// is gone. Runs off-main (network + AES + JPEG per changed photo); a
    /// failed fetch just leaves that member's old thumbnail (or nothing) in
    /// place — the banner falls back to a monogram, never an error.
    public static func sync(origin: String, avatars: [(uid: String, source: AvatarSource?)]) async {
        let fm = FileManager.default
        let dir = directory()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (uid, source) in avatars {
            let thumb = thumbURL(dir, origin: origin, uid: uid)
            let src = sourceURL(dir, origin: origin, uid: uid)
            guard let source else {
                try? fm.removeItem(at: thumb)
                try? fm.removeItem(at: src)
                continue
            }
            // Unchanged blob + file still present → nothing to do (the
            // overwhelmingly common case on every refresh).
            if (try? String(contentsOf: src, encoding: .utf8)) == source.blobID,
               fm.fileExists(atPath: thumb.path) { continue }
            // Eleven's banner face is the bundled brand mark: nothing to fetch.
            if source.isElevenMark {
                if let png = ElevenBrand.iconData, let jpeg = processImage(png, maxDim: thumbMaxDim)?.bytes {
                    store(jpeg: jpeg, blobID: source.blobID, origin: origin, uid: uid)
                }
                continue
            }
            guard let url = source.url,
                  let (cipher, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let key = try? GroupKey(base64url: source.keyB64),
                  let plain = try? key.decryptBytes(cipher),
                  let jpeg = processImage(plain, maxDim: thumbMaxDim)?.bytes
            else { continue }
            store(jpeg: jpeg, blobID: source.blobID, origin: origin, uid: uid)
        }
    }

    /// Write one thumbnail + its source marker (split out so tests can seed the
    /// cache without a network).
    static func store(jpeg: Data, blobID: String, origin: String, uid: String) {
        let dir = directory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? jpeg.write(to: thumbURL(dir, origin: origin, uid: uid), options: .atomic)
        try? Data(blobID.utf8).write(to: sourceURL(dir, origin: origin, uid: uid), options: .atomic)
    }
}
