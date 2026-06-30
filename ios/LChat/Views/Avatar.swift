import SwiftUI

// A simple initials circle. The native sidebar uses initials rather than loading
// the encrypted profile-photo blobs — the feed webview already renders real avatars
// inside a thread; the sidebar just needs a stable, recognisable glyph per chat.
struct Avatar: View {
    let name: String
    var size: CGFloat = 40

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                Text(initial)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            )
    }

    private var initial: String {
        let s = String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        return s.isEmpty ? "?" : s
    }

    private var color: Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .red]
        var h = 5381
        for b in name.utf8 { h = (h &* 33) &+ Int(b) }
        return palette[abs(h) % palette.count]
    }
}
