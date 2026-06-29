#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

// Mac only: put the chat name in the native window titlebar so it isn't the
// generic app name. The back button + settings menu render in the app's own
// navigation bar — Catalyst's titlebar pins the system title to the leading edge
// and groups NSToolbar items on the trailing side, and custom-view toolbar items
// (NSToolbarItem.view) aren't available under Catalyst, so a chevron can't be
// placed cleanly to the left of the title there.
struct MacWindowTitle: UIViewControllerRepresentable {
    let title: String

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        let title = self.title
        DispatchQueue.main.async {
            guard let scene = vc.view.window?.windowScene else { return }
            scene.title = title
            scene.titlebar?.titleVisibility = .visible
        }
    }
}
#endif
