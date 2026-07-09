import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// The initials fallback for a notification's sender image: without one, a
// communication notification shows the system's gray silhouette — so senders
// with no profile photo get the SAME monogram the app draws for them (Avatar
// on iOS, the Mac's circles): first initial, white, over a colour hashed from
// the name. Keep initial(for:)/paletteIndex(for:) in lockstep with
// ios/LChat/Views/Avatar.swift so a person's banner face matches their in-app
// face. Rendered square — the notification pipeline circle-crops it.
public enum MonogramImage {
    /// The uppercased first character, "?" for an all-whitespace name —
    /// Avatar.initial verbatim.
    static func initial(for name: String) -> String {
        let s = String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        return s.isEmpty ? "?" : s
    }

    /// djb2 over the name's UTF-8, mod the 8-colour palette — Avatar.color verbatim.
    static func paletteIndex(for name: String) -> Int {
        var h = 5381
        for b in name.utf8 { h = (h &* 33) &+ Int(b) }
        return abs(h) % 8
    }

    #if canImport(UIKit) || canImport(AppKit)
    // The concrete twins of Avatar's SwiftUI palette (.blue, .purple, …).
    #if canImport(UIKit)
    private static let palette: [UIColor] = [
        .systemBlue, .systemPurple, .systemPink, .systemOrange,
        .systemGreen, .systemTeal, .systemIndigo, .systemRed,
    ]
    #else
    private static let palette: [NSColor] = [
        .systemBlue, .systemPurple, .systemPink, .systemOrange,
        .systemGreen, .systemTeal, .systemIndigo, .systemRed,
    ]
    #endif

    /// PNG bytes of the monogram tile, or nil if rendering fails.
    public static func pngData(name: String, size: CGFloat = 256) -> Data? {
        let color = palette[paletteIndex(for: name)]
        let text = initial(for: name) as NSString
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        #if canImport(UIKit)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size * 0.42, weight: .semibold),
            .foregroundColor: UIColor.white,
        ]
        let img = UIGraphicsImageRenderer(size: rect.size).image { ctx in
            color.setFill()
            ctx.fill(rect)
            let s = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (size - s.width) / 2, y: (size - s.height) / 2),
                      withAttributes: attrs)
        }
        return img.pngData()
        #else
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size * 0.42, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let img = NSImage(size: rect.size)
        img.lockFocus()
        color.setFill()
        rect.fill()
        let s = text.size(withAttributes: attrs)
        text.draw(at: CGPoint(x: (size - s.width) / 2, y: (size - s.height) / 2),
                  withAttributes: attrs)
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
        #endif
    }
    #endif
}
