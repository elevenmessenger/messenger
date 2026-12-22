import LChatCore
import SwiftUI

// 🤖 Mac host for "Make sure you can always get back in" (LChatCore WayIn): a
// sheet on the main window with no Close. The ways out are a phrase or both
// warnings.
struct MacWayInSheet: ViewModifier {
    @ObservedObject private var wayIn = WayIn.shared
    @StateObject private var signIn = MacHomeSignIn()

    func body(content: Content) -> some View {
        content
            .modifier(WayInWatcher(model: wayIn))
            .sheet(isPresented: Binding(get: { wayIn.step != .none }, set: { _ in })) {
                WayInView(model: wayIn, deviceNoun: "Mac", doors: signIn.phraseDoors,
                          primaryStyle: MacDoorButtonStyle(prominent: true),
                          secondaryStyle: MacDoorButtonStyle(prominent: false))
                    .padding(28)
                    .frame(width: 420)
                    .frame(minHeight: 380)
                    .interactiveDismissDisabled()
            }
    }
}
