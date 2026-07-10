import Foundation
import CoreGraphics

// 🤖 BlurHash (blurha.sh) — the compact DCT thumbnail that stands in for a
// photo while its blob downloads + decrypts. The hash is DERIVED FROM IMAGE
// CONTENT, so it is user content: it rides inside the encrypted payload as
// `attachments[].bh` (beside w/h/name), never as server metadata. ~30 chars
// of base83 for a 4×3 component hash.
//
// Ported from the reference implementation (github.com/woltapp/blurhash, MIT);
// trimmed to what the app uses: encode from a CGImage, decode to a CGImage.
public enum Blurhash {
    private static let alphabet = Array(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~")
    private static let charValue: [Character: Int] = {
        var m: [Character: Int] = [:]
        for (i, c) in alphabet.enumerated() { m[c] = i }
        return m
    }()

    // ---- encode --------------------------------------------------------------

    /// Encode a (small!) CGImage — callers downsample first; DCT cost is
    /// O(pixels × components). 4×3 components suit chat thumbnails.
    public static func encode(_ image: CGImage, componentsX: Int = 4, componentsY: Int = 3) -> String? {
        guard (1...9).contains(componentsX), (1...9).contains(componentsY) else { return nil }
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        guard let data = rgbaPixels(image) else { return nil }

        var factors: [(Double, Double, Double)] = []
        for y in 0..<componentsY {
            for x in 0..<componentsX {
                let normalisation = (x == 0 && y == 0) ? 1.0 : 2.0
                var r = 0.0, g = 0.0, b = 0.0
                for py in 0..<h {
                    for px in 0..<w {
                        let basis = normalisation
                            * cos(Double.pi * Double(x) * Double(px) / Double(w))
                            * cos(Double.pi * Double(y) * Double(py) / Double(h))
                        let i = (py * w + px) * 4
                        r += basis * sRGBToLinear(Int(data[i]))
                        g += basis * sRGBToLinear(Int(data[i + 1]))
                        b += basis * sRGBToLinear(Int(data[i + 2]))
                    }
                }
                let scale = 1.0 / Double(w * h)
                factors.append((r * scale, g * scale, b * scale))
            }
        }

        let dc = factors[0]
        let ac = factors.dropFirst()
        var hash = ""
        hash += base83(componentsX - 1 + (componentsY - 1) * 9, length: 1)
        let maxAC = ac.reduce(0.0) { m, f in max(m, abs(f.0), abs(f.1), abs(f.2)) }
        let quantMax = ac.isEmpty ? 0 : max(0, min(82, Int(floor(maxAC * 166 - 0.5))))
        let acNorm = Double(quantMax + 1) / 166
        hash += base83(quantMax, length: 1)
        hash += base83(encodeDC(dc), length: 4)
        for f in ac { hash += base83(encodeAC(f, maximum: acNorm), length: 2) }
        return hash
    }

    // ---- decode --------------------------------------------------------------

    /// Decode to a tiny CGImage (the renderer scales it up; blurriness IS the
    /// look, so 32px on the long edge is plenty). Nil on a malformed hash.
    public static func decode(_ hash: String, width: Int = 32, height: Int = 24,
                              punch: Double = 1) -> CGImage? {
        let chars = Array(hash)
        guard chars.count >= 6, let sizeFlag = value(chars[0]) else { return nil }
        let cy = (sizeFlag / 9) + 1
        let cx = (sizeFlag % 9) + 1
        guard chars.count == 4 + 2 * cx * cy, let quantMax = value(chars[1]) else { return nil }
        let maxAC = Double(quantMax + 1) / 166

        var colours: [(Double, Double, Double)] = []
        guard let dcValue = value(String(chars[2..<6])) else { return nil }
        colours.append(decodeDC(dcValue))
        for i in 1..<(cx * cy) {
            guard let acValue = value(String(chars[(4 + i * 2)..<(6 + i * 2)])) else { return nil }
            colours.append(decodeAC(acValue, maximum: maxAC * punch))
        }

        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for py in 0..<height {
            for px in 0..<width {
                var r = 0.0, g = 0.0, b = 0.0
                for j in 0..<cy {
                    for i in 0..<cx {
                        let basis = cos(Double.pi * Double(px) * Double(i) / Double(width))
                            * cos(Double.pi * Double(py) * Double(j) / Double(height))
                        let c = colours[i + j * cx]
                        r += c.0 * basis
                        g += c.1 * basis
                        b += c.2 * basis
                    }
                }
                let o = (py * width + px) * 4
                pixels[o] = UInt8(linearToSRGB(r))
                pixels[o + 1] = UInt8(linearToSRGB(g))
                pixels[o + 2] = UInt8(linearToSRGB(b))
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: cs,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    // ---- pieces ---------------------------------------------------------------

    private static func rgbaPixels(_ image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }

    private static func encodeDC(_ c: (Double, Double, Double)) -> Int {
        (linearToSRGB(c.0) << 16) + (linearToSRGB(c.1) << 8) + linearToSRGB(c.2)
    }

    private static func decodeDC(_ value: Int) -> (Double, Double, Double) {
        (sRGBToLinear((value >> 16) & 255), sRGBToLinear((value >> 8) & 255),
         sRGBToLinear(value & 255))
    }

    private static func encodeAC(_ c: (Double, Double, Double), maximum: Double) -> Int {
        func q(_ v: Double) -> Int {
            max(0, min(18, Int(floor(signPow(v / maximum, 0.5) * 9 + 9.5))))
        }
        return q(c.0) * 19 * 19 + q(c.1) * 19 + q(c.2)
    }

    private static func decodeAC(_ value: Int, maximum: Double) -> (Double, Double, Double) {
        func d(_ v: Int) -> Double { signPow((Double(v) - 9) / 9, 2) * maximum }
        return (d(value / (19 * 19)), d((value / 19) % 19), d(value % 19))
    }

    private static func signPow(_ v: Double, _ exp: Double) -> Double {
        (v < 0 ? -1 : 1) * pow(abs(v), exp)
    }

    private static func sRGBToLinear(_ v: Int) -> Double {
        let f = Double(v) / 255
        return f <= 0.04045 ? f / 12.92 : pow((f + 0.055) / 1.055, 2.4)
    }

    private static func linearToSRGB(_ v: Double) -> Int {
        let f = max(0, min(1, v))
        let s = f <= 0.0031308 ? f * 12.92 : 1.055 * pow(f, 1 / 2.4) - 0.055
        return Int(s * 255 + 0.5)
    }

    private static func base83(_ value: Int, length: Int) -> String {
        var out = ""
        for i in 1...length {
            let digit = (value / Int(pow(83.0, Double(length - i)))) % 83
            out.append(alphabet[digit])
        }
        return out
    }

    private static func value(_ c: Character) -> Int? { charValue[c] }

    private static func value(_ s: any StringProtocol) -> Int? {
        var out = 0
        for c in s {
            guard let v = charValue[c] else { return nil }
            out = out * 83 + v
        }
        return out
    }
}
