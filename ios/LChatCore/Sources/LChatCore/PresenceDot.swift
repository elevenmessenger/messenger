import SwiftUI

// The presence dot worn by DM/self avatars in the chat lists: green = online,
// yellow = away, nothing otherwise. Colours match the web's .presence-dot
// (style.css) so a member reads the same everywhere. The `ring` is the
// surface behind the avatar — it fakes the punched-out gap between photo and
// dot, exactly like the web's border trick.
public struct PresenceDot: View {
    let state: String?
    let ring: Color

    public init(_ state: String?, ring: Color) {
        self.state = state
        self.ring = ring
    }

    public var body: some View {
        if state == "online" || state == "away" {
            ZStack {
                Circle().fill(ring).frame(width: 15, height: 15)
                Circle()
                    .fill(state == "online"
                        ? Color(red: 0x34 / 255, green: 0xC7 / 255, blue: 0x59 / 255)
                        : Color(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x00 / 255))
                    .frame(width: 10.5, height: 10.5)
            }
            .accessibilityLabel(state == "online" ? "Online" : "Away")
        }
    }
}
