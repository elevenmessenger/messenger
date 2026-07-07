import LChatCore
import SwiftUI

// A circle for a chat or person. Shows initials over a name-hashed colour by
// default; when handed an AvatarSource it fetches + decrypts that profile/group
// photo (via AvatarLoader) and swaps it in once it loads — mirroring paintAvatar
// in web/static/chat.js (initials first, the real photo when it resolves). The
// encrypted-blob fetch keeps E2E intact: the server only ever serves ciphertext.
struct Avatar: View {
    let name: String
    var size: CGFloat = 40
    var source: AvatarSource? = nil
    // A ready, already-decoded image to show directly — e.g. an instance's plaintext
    // server photo (/api/server-avatar), which isn't an E2E blob so it doesn't go
    // through AvatarSource/AvatarLoader. Wins over the fetched `source`/initials.
    var photo: UIImage? = nil
    // An app-thread's emoji glyph (⏰, ✓, …) — replaces the initial.
    var glyph: String? = nil

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let shown = photo ?? image {
                Image(uiImage: shown).resizable().scaledToFill()
            } else if let glyph {
                Circle().fill(.primary.opacity(0.08))
                Text(glyph).font(.system(size: size * 0.5))
            } else {
                Circle().fill(color)
                Text(initial)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: source) { await load() }
    }

    private func load() async {
        guard let source else { image = nil; return }
        // A decoded photo shows instantly; otherwise fall to initials and fetch.
        if let cached = AvatarLoader.shared.cached(source.blobID) { image = cached; return }
        image = nil
        let img = await AvatarLoader.shared.image(source)
        // The row may have been recycled onto another chat while we awaited; the
        // id-keyed task is cancelled in that case, so don't stomp the new photo.
        if !Task.isCancelled { image = img }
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
