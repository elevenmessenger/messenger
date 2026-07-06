import Foundation
import AVFoundation
import UniformTypeIdentifiers

// Plays a decrypted video WITHOUT writing plaintext to disk: an AVURLAsset on
// a custom scheme whose resource loader serves byte ranges straight from the
// in-memory Data. AVPlayer can't otherwise play from memory — handing it a
// file would mean silently persisting decrypted bytes, the same posture
// problem QuickLook has (see the photo lightbox).
//
// NB: AVAssetResourceLoader holds its delegate WEAKLY — whoever presents the
// player must keep this loader alive for the asset's lifetime.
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
