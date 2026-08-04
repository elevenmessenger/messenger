import Foundation

// The app-pane webviews' "open this app as its own surface" handoff: App
// Studio's Open button posts {openAppThread:{app,title}} from an embed
// (shell.js memberAdmin.openApp) instead of navigating its own page — an
// in-pane navigation would render the target app inside App Studio's window.
// Each platform's webview bridge forwards the request here, and whichever
// surface owns navigation consumes it (Mac: the active NativeChatView via
// nativeOpenThread's "app:" path; iOS: LChatApp's navigation path), opening
// or creating the app's personal thread as a real native surface.
public extension Notification.Name {
    static let lchatOpenAppThread = Notification.Name("lchatOpenAppThread")
}
