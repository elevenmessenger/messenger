import LChatCore
import SwiftUI

// 🤖 iOS host for "Make sure you can always get back in" (LChatCore WayIn): a
// full screen over the space just joined, with no swipe or Close. The ways
// out are a phrase or both warnings.
struct WayInCover: ViewModifier {
    @ObservedObject private var wayIn = WayIn.shared
    @StateObject private var signIn = HomeSignInModel()

    func body(content: Content) -> some View {
        content
            .modifier(WayInWatcher(model: wayIn))
            .fullScreenCover(isPresented: Binding(get: { wayIn.step != .none }, set: { _ in })) {
                ScrollView {
                    WayInView(model: wayIn,
                              doors: signIn.phraseDoors,
                              primaryStyle: DoorButtonStyle(prominent: true),
                              secondaryStyle: DoorButtonStyle(prominent: false))
                        .padding(.horizontal, 24)
                        .padding(.vertical, 16)
                        .containerRelativeFrame(.vertical, alignment: .center) { h, _ in max(h - 32, 0) }
                }
            }
    }
}
