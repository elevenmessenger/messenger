import UIKit

struct ProcessedImage {
    let data: Data
    let type: String
    let w: Int
    let h: Int
}

// Downscale to a 2048px long edge and re-encode before upload. Re-encoding also
// strips EXIF/GPS — the same reasoning as processImage() in chat.js. There is no
// server-side image proxy (it only ever holds ciphertext), so this happens here.
func processImageForUpload(_ data: Data, fileType: String?) -> ProcessedImage? {
    guard let src = UIImage(data: data), let cg = src.cgImage else { return nil }
    let pw = CGFloat(cg.width), ph = CGFloat(cg.height)
    let maxDim: CGFloat = 2048
    let scale = min(1, maxDim / max(pw, ph))
    let w = max(1, Int((pw * scale).rounded()))
    let h = max(1, Int((ph * scale).rounded()))
    let isPNG = (fileType == "image/png")

    let target = CGSize(width: w, height: h)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = !isPNG
    let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
        src.draw(in: CGRect(origin: .zero, size: target))
    }

    if isPNG, let out = rendered.pngData() {
        return ProcessedImage(data: out, type: "image/png", w: w, h: h)
    }
    guard let out = rendered.jpegData(compressionQuality: 0.85) else { return nil }
    return ProcessedImage(data: out, type: "image/jpeg", w: w, h: h)
}
