import Foundation

// 🤖 Does this event deserve to interrupt someone? The native twin of the web's
// eventNotifies (apps.js): a mini-app's events are SILENT by default — a
// whiteboard stroke, a to-do tick, a re-order are state, not news — and an app
// opts specific types in.
//
// Two ways an event speaks, matching the web exactly:
//   • it carries `notice: { title, body }` — the one field that alerts
//     everywhere (a fired reminder), needing no declaration;
//   • its type is listed in the owning app's `notifies` declaration — read here
//     from the app schema (Schemas/<app>.json), the same file the web imports,
//     so the two platforms can't drift.
//
// Anything that isn't a namespaced mini-app event — a plain chat message, a
// reaction, an unnamespaced payload — is not ours to silence: it notifies, and
// the caller's own rules (reactions notify only the reacted-to author, mutes,
// blocks) apply as before.
//
// This is belt-and-braces, not the enforcement: the sender stamps the same
// answer on the message envelope (`notify`, hub.go wsIn.Notify) so the server
// skips the push fan-out entirely. That server gate is what makes an event
// truly silent on iOS, where an arrived push must always leave *something*
// behind. This check covers the paths no push gate can: the Mac's local
// banners, which come off the WebSocket, and an instance running older code.
public enum AppNotify {
    /// Decide from an already-decrypted payload object.
    nonisolated public static func merits(event obj: [String: Any]) -> Bool {
        guard let type = obj["type"] as? String, !type.isEmpty, type != "chat" else {
            return true // a plain chat message
        }
        if type == "reaction" { return true } // its own author-only rule, applied by the caller
        // An event the app itself gave words to speaks anywhere.
        if let notice = obj["notice"] as? [String: Any],
           let title = notice["title"] as? String, !title.isEmpty { return true }
        // Namespaced app events are the only ones this gate silences.
        guard let dot = type.firstIndex(of: "."), dot != type.startIndex else { return true }
        return declaredTypes(String(type[type.startIndex..<dot])).contains(type)
    }

    /// Decide straight from a ciphertext blob. An undecryptable blob notifies —
    /// silence must never be a side effect of a missing key.
    nonisolated public static func merits(blob: String, key: GroupKey) -> Bool {
        guard let data = try? key.decryptData(blob: blob),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return true }
        return merits(event: obj)
    }

    /// The `notifies` list an app schema declares. Read (and cached) off the
    /// bundled schema — the byte-identical copy of web/static/apps/schemas.
    /// An app with no schema declares nothing, so its events stay silent unless
    /// they carry a notice; that's the same default the web applies to an app
    /// that declares nothing.
    nonisolated static func declaredTypes(_ appID: String) -> Set<String> {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let hit = cache[appID] { return hit }
        var types = Set<String>()
        if let url = Bundle.module.url(forResource: appID, withExtension: "json", subdirectory: "Schemas"),
           let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let declared = obj["notifies"] as? [String] {
            types = Set(declared)
        }
        cache[appID] = types
        return types
    }

    private nonisolated(unsafe) static var cache: [String: Set<String>] = [:]
    private static let cacheLock = NSLock()
}
