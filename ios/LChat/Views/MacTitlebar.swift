#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

// Mac only: promote the chat name into the native window titlebar and hang the
// settings menu ("…") off a titlebar toolbar item, so the in-app navigation bar
// can be hidden on the Mac. The menu items just flip the same SwiftUI state the
// iOS menu uses, reusing its rename alert / leave confirmation.
struct MacTitlebar: UIViewControllerRepresentable {
    let title: String
    let signedInAs: String
    let onRename: () -> Void
    let onLeave: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        context.coordinator.latest = self
        // The view may not be in a window yet on first layout; retry next runloop.
        DispatchQueue.main.async {
            guard let scene = vc.view.window?.windowScene else { return }
            scene.title = title
            context.coordinator.install(on: scene)
        }
    }

    final class Coordinator: NSObject, NSToolbarDelegate {
        var latest: MacTitlebar?
        private weak var menuItem: NSMenuToolbarItem?
        private var installed = false
        private static let settingsID = NSToolbarItem.Identifier("settings")

        func install(on scene: UIWindowScene) {
            guard let titlebar = scene.titlebar else { return }
            if !installed {
                let toolbar = NSToolbar(identifier: "lchat.titlebar")
                toolbar.delegate = self
                titlebar.titleVisibility = .visible
                titlebar.toolbar = toolbar
                installed = true
            }
            // Refresh the menu so "Signed in as …" tracks renames.
            menuItem?.itemMenu = buildMenu()
        }

        private func buildMenu() -> UIMenu {
            let signedIn = UIAction(title: "Signed in as \(latest?.signedInAs ?? "")",
                                    attributes: .disabled) { _ in }
            let rename = UIAction(title: "Change screen name…",
                                  image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.latest?.onRename()
            }
            let leave = UIAction(title: "Leave chat",
                                 image: UIImage(systemName: "rectangle.portrait.and.arrow.right"),
                                 attributes: .destructive) { [weak self] _ in
                self?.latest?.onLeave()
            }
            return UIMenu(children: [signedIn, rename, leave])
        }

        // MARK: NSToolbarDelegate

        func toolbar(_ toolbar: NSToolbar,
                     itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                     willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
            guard itemIdentifier == Self.settingsID else { return nil }
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.image = UIImage(systemName: "ellipsis.circle")
            item.showsIndicator = false
            item.itemMenu = buildMenu()
            menuItem = item
            return item
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace, Self.settingsID]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace, Self.settingsID]
        }
    }
}
#endif
