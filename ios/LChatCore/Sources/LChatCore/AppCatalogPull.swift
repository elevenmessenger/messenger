import WebKit
import os

let catalogLog = Logger(subsystem: "com.elevenmessenger.messenger", category: "catalog")

// 🤖 The live half of the registry's catalogue (docs/native-apps.md app-host
// protocol): any embed page that booted the web app framework can answer
// window.lchatNative.appCatalog() — the full registered-app set across all
// three tiers (built-in, admin custom, member). The platform web bridges call
// pull() when a page reports ready, and again (forced) on a {catalogChanged}
// post, so the registry learns this space's custom and member apps the first
// time any webview opens and stays current as the set changes.
public enum AppCatalogPull {
    /// Pull the catalogue from a ready embed page into the origin's registry.
    /// Cheap once a live report has landed (one pull per launch unless
    /// forced). Tolerant of instances still serving a pre-bridge deploy —
    /// the eval answers null there and nothing changes.
    @MainActor
    public static func pull(from web: WKWebView, origin: String, force: Bool = false) {
        guard force || !AppRegistry.shared(origin: origin).hasLiveReport else { return }
        let js = "window.lchatNative && window.lchatNative.appCatalog"
            + " ? JSON.stringify(window.lchatNative.appCatalog()) : null"
        web.evaluateJavaScript(js) { result, err in
            guard let json = result as? String, !json.isEmpty else {
                let why = err.map(String.init(describing:)) ?? "bridge absent or page booting"
                catalogLog.notice("catalogue pull: no report (\(why, privacy: .public))")
                return
            }
            Task { @MainActor in
                AppRegistry.shared(origin: origin).update(reportJSON: Data(json.utf8))
            }
        }
    }
}
