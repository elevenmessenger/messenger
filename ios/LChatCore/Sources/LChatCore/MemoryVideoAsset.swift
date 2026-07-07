import Foundation
import AVFoundation
import UniformTypeIdentifiers
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#else
import UIKit
#endif

// Plays a decrypted video WITHOUT writing plaintext to disk: an AVURLAsset on
// a custom scheme whose resource loader serves byte ranges straight from the
// in-memory Data. AVPlayer can't otherwise play from memory — handing it a
// file would mean silently persisting decrypted bytes, the same posture
// problem QuickLook has (see the photo lightbox).
//
// NB: AVAssetResourceLoader holds its delegate WEAKLY — whoever presents the
// player must keep this loader alive for the asset's lifetime.
/// A poster frame for a clip held in memory (staged-chip previews, and
/// anything else that wants a quick look at second zero) — the same in-memory
/// loader the player uses, so the plaintext never touches disk.
public func videoPosterImage(data: Data, mimeType: String?,
                             maxDim: Double = 288) async -> PlatformImage? {
    let loader = MemoryVideoAsset(data: data, mimeType: mimeType)
    let generator = AVAssetImageGenerator(asset: loader.makeAsset())
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: maxDim, height: maxDim)
    guard let cg = try? await generator.image(at: .zero).image else { return nil }
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    #else
    return UIImage(cgImage: cg)
    #endif
}

public final class MemoryVideoAsset: NSObject, AVAssetResourceLoaderDelegate {
    private let data: Data
    private let utiType: String
    private let queue = DispatchQueue(label: "lchat.memory-video")

    public init(data: Data, mimeType: String?) {
        self.data = data
        self.utiType = mimeType.flatMap { UTType(mimeType: $0)?.identifier }
            ?? UTType.mpeg4Movie.identifier
        super.init()
    }

    /// The playable asset. The custom scheme forces every load through the
    /// resource loader; the bogus host/path are never used.
    public func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: URL(string: "lchat-mem://video/clip")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource
                               loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = utiType
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }
        if let request = loadingRequest.dataRequest {
            let from = Int(request.requestedOffset)
            let length = request.requestsAllDataToEndOfResource
                ? data.count - from
                : min(request.requestedLength, data.count - from)
            if from >= 0, length > 0, from + length <= data.count {
                request.respond(with: data.subdata(in: from ..< from + length))
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}
