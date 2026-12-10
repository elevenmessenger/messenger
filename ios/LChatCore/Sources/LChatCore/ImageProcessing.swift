import Foundation
import ImageIO
import UniformTypeIdentifiers
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#else
import UIKit
#endif

// The native twin of shell.js processImage: cap the long edge at 2048, re-encode
// as JPEG 0.85. The re-encode is the privacy step — a fresh CGImageDestination
// with no copied properties writes NO EXIF/GPS, exactly like the web's canvas
// round-trip. Pure ImageIO/CoreGraphics, so it runs on both platforms.
public let maxImageDim = 2048.0            // shell.js MAX_IMAGE_DIM
public let maxUploadBytes = 25 << 20       // shell.js MAX_UPLOAD (matches internal/messenger/server.go)
public let maxVideoUploadBytes = 50 << 20  // shell.js MAX_VIDEO_UPLOAD

/// Downscale + re-encode an image for upload. Returns the JPEG bytes and the
/// final pixel dimensions (which ride inside the encrypted payload so the feed
/// can reserve the box before the blob loads), or nil for undecodable data.
public func processImage(_ data: Data, maxDim: Double = maxImageDim) -> (bytes: Data, w: Int, h: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    // kCGImageSourceCreateThumbnailWithTransform bakes in the EXIF orientation,
    // like the browser's createImageBitmap does, so portrait photos stay upright
    // once the metadata is stripped.
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxDim,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          let bytes = jpegData(from: image) else { return nil }
    return (bytes, image.width, image.height)
}

/// JPEG-encode a CGImage with a fresh destination (no metadata copied) — the
/// shared tail of processImage and the video poster extraction.
public func jpegData(from image: CGImage, quality: Double = 0.85) -> Data? {
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return out as Data
}

// ---- display-side decode ----------------------------------------------------

/// Long-edge pixel caps for the two display classes a decoded blob can land
/// in: a feed photo/poster box tops out at 320pt (~960px @3x), an avatar
/// circle at 54pt. Decoding to the class instead of the full 2048px upload
/// cuts a photo's bitmap from ~13 MB to ~3 MB — and cuts the decode time the
/// same way.
public let feedImageMaxPixel = 1024
public let avatarImageMaxPixel = 256

/// Decode image bytes into a bitmap that is ready to draw. UIImage(data:) /
/// NSImage(data:) don't decode — they defer the JPEG→bitmap work to the first
/// draw, which lands on the MAIN thread as the row scrolls in (the 1-2s
/// can't-scroll freeze on image-heavy chats). Call this off-main instead:
/// kCGImageSourceShouldCacheImmediately forces the decode here and now, on the
/// caller's thread, downsampled to `maxPixel` on the long edge.
///
/// Pass nil for a full-fidelity decode (the lightbox's upgrade pass, Mac
/// animated GIFs that need NSImage's multi-frame rep) — still forced eagerly
/// on iOS via preparingForDisplay so no path defers to first draw.
public func decodeImageForDisplay(_ data: Data, maxPixel: Int?) -> PlatformImage? {
    guard let maxPixel else {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        return NSImage(data: data)
        #else
        guard let img = UIImage(data: data) else { return nil }
        return img.preparingForDisplay() ?? img
        #endif
    }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,   // bake in EXIF orientation
        kCGImageSourceShouldCacheImmediately: true,         // decode NOW, on this thread
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        // ImageIO couldn't thumbnail it (rare) — the platform decoder gets a try.
        return PlatformImage(data: data)
    }
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    #else
    return UIImage(cgImage: cg)
    #endif
}
