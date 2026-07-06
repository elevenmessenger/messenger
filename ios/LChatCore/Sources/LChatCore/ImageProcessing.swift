import Foundation
import ImageIO
import UniformTypeIdentifiers

// The native twin of shell.js processImage: cap the long edge at 2048, re-encode
// as JPEG 0.85. The re-encode is the privacy step — a fresh CGImageDestination
// with no copied properties writes NO EXIF/GPS, exactly like the web's canvas
// round-trip. Pure ImageIO/CoreGraphics, so it runs on both platforms.
public let maxImageDim = 2048.0            // shell.js MAX_IMAGE_DIM
public let maxUploadBytes = 25 << 20       // shell.js MAX_UPLOAD (matches main.go)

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
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return (out as Data, image.width, image.height)
}
