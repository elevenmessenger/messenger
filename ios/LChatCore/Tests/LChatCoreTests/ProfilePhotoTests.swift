import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LChatCore

// 🤖 The pipeline behind ThreadStore.setProfilePhoto (#1522): downscale and
// re-encode, then seal under the INSTANCE key. Both halves carry a promise —
// the 400px bound is the web's avatar bound (uploadAvatar), so an iPhone and a
// browser put the same thing in the space; the re-encode is what strips EXIF,
// which is the difference between sharing your face and sharing where you were
// standing. The network legs (upload + /api/avatar) have no coverage here:
// LChatCore has no URLProtocol stub yet, and inventing one belongs in its own
// change.
final class ProfilePhotoTests: XCTestCase {

    /// A solid-colour JPEG of a given size, optionally carrying GPS metadata —
    /// what a camera-roll photo looks like on the way in.
    private func jpeg(width: Int, height: Int, withGPS: Bool = false) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if withGPS {
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 53.3498,
                kCGImagePropertyGPSLongitude: 6.2603,
            ] as CFDictionary
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func properties(of data: Data) throws -> [CFString: Any] {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
    }

    func testAvatarBoundMatchesTheWeb() throws {
        // uploadAvatar in web/static/shell.js: processImage(file, 400). A photo
        // that came out bigger would mean the phone shipping a camera original
        // to every member of the space.
        let big = try jpeg(width: 2400, height: 1600)
        let processed = try XCTUnwrap(processImage(big, maxDim: 400))
        XCTAssertEqual(max(processed.w, processed.h), 400, "the long edge lands on the bound")
        XCTAssertEqual(processed.h, 267, "and the aspect ratio survives (1600/2400 × 400)")
        XCTAssertLessThan(processed.bytes.count, big.count, "a downscale that grew the file is not a downscale")
    }

    func testASmallPhotoIsNotUpscaled() throws {
        // Someone's 120px avatar from another service stays 120px — blowing it
        // up to the bound would only cost bytes and sharpness.
        let small = try jpeg(width: 120, height: 120)
        let processed = try XCTUnwrap(processImage(small, maxDim: 400))
        XCTAssertEqual(processed.w, 120)
        XCTAssertEqual(processed.h, 120)
    }

    func testTheReEncodeStripsLocationMetadata() throws {
        let located = try jpeg(width: 800, height: 800, withGPS: true)
        XCTAssertNotNil(try properties(of: located)[kCGImagePropertyGPSDictionary],
                        "the fixture really does carry GPS, or this test proves nothing")

        let processed = try XCTUnwrap(processImage(located, maxDim: 400))

        XCTAssertNil(try properties(of: processed.bytes)[kCGImagePropertyGPSDictionary],
                     "a profile photo must not tell the space where it was taken")
    }

    func testSealedBytesRoundTripUnderTheInstanceKey() throws {
        // A profile photo is all-members content, so it is sealed under the
        // instance key rather than any thread key — every member can open it,
        // and the server holds only ciphertext.
        let key = try GroupKey(base64url: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        let processed = try XCTUnwrap(processImage(try jpeg(width: 900, height: 900), maxDim: 400))

        let sealed = try key.encryptBytes(processed.bytes)

        XCTAssertNotEqual(sealed, processed.bytes, "the uploaded bytes are not the image")
        XCTAssertEqual(try key.decryptBytes(sealed), processed.bytes, "and they come back exactly")
    }

    func testAnotherKeyCannotOpenIt() throws {
        let mine = try GroupKey(base64url: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        let theirs = try GroupKey(base64url: "Hx4dHBsaGRgXFhUUExIREA8ODQwLCgkIBwYFBAMCAQA")
        let sealed = try mine.encryptBytes(try XCTUnwrap(processImage(try jpeg(width: 400, height: 400), maxDim: 400)).bytes)

        XCTAssertThrowsError(try theirs.decryptBytes(sealed))
    }

    func testGarbageIsRejectedRatherThanUploaded() throws {
        // The picker can hand back something that isn't an image at all; it
        // must fail here, before anything is sealed or sent.
        XCTAssertNil(processImage(Data("not an image".utf8), maxDim: 400))
        XCTAssertNil(processImage(Data(), maxDim: 400))
    }
}
