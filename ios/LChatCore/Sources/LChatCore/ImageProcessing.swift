import Foundation
import ImageIO
import UniformTypeIdentifiers

// The native twin of shell.js processImage: cap the long edge at 2048, re-encode
// as JPEG 0.85. The re-encode is the privacy step — a fresh CGImageDestination
// with no copied properties writes NO EXIF/GPS, exactly like the web's canvas
// round-trip. Pure ImageIO/CoreGraphics, so it runs on both platforms.
public let maxImageDim = 2048.0            // shell.js MAX_IMAGE_DIM
public let maxUploadBytes = 25 << 20       // shell.js MAX_UPLOAD (matches main.go)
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
