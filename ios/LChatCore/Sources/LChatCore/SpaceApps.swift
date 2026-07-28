import Foundation

// 🤖 The native side of the web's `spaceapps` registry (apps.js installsApp —
// the spaceapps event family): which mini-apps are installed FOR THE WHOLE
// SPACE is E2E fold state — encrypted spaceapps.add / spaceapps.remove events
// in the hidden all-members space thread's log (docs/space-apps.md), seeded
// from that thread's encrypted slot-"apps" snapshot — so the server never
// learns which app (or that one) was installed. GroupApps' twin one level up;
// this file is the pure, testable half (SpaceAppsVectorTests transcribes
// test/event-vectors/spaceapps.json). SpaceAppsStore feeds it.
public enum SpaceApps {
    /// One space-wide install, as the web folds it: the item id IS the app
    /// name, so re-installing is idempotent and a remove needs no lookup.
    /// Unlike a group item it carries the installer's `uid` — the admins-only
    /// install policy filters by it at read time. Codable so the store can
    /// park the folded list across launches (installs must survive relaunch).
    public struct Item: Equatable, Identifiable, Sendable, Codable {
        public let id: String // the installed app's name ("bookmarks", …)
        public var by: String
        public var ts: Int64  // ms, as stamped by the installer
        public var uid: String
        public init(id: String, by: String, ts: Int64, uid: String) {
            self.id = id
            self.by = by
            self.ts = ts
            self.uid = uid
        }
    }

    /// One spaceapps.* wire event, keyed by its server message id so pages can
    /// fold in any arrival order and a recompute stays deterministic.
    public struct Event: Equatable, Sendable {
        public let type: String // "spaceapps.add" | "spaceapps.remove"
        public let app: String
        public let by: String
        public let ts: Int64
        public let uid: String
        public init(type: String, app: String, by: String, ts: Int64, uid: String) {
            self.type = type
            self.app = app
            self.by = by
            self.ts = ts
            self.uid = uid
        }
    }

    // The spaceapps.* wire shape — the event fields plus the transport
    // envelope's name/ts/uid (ts is ms; tolerate a float, JS numbers are
    // doubles). Mirrors ChatFeedModel.GroupAppsWire.
    private struct Wire: Decodable {
        let type: String?
        let app: String?
        let name: String?
        let ts: Double?
        let uid: String?
    }

    /// Decode one decrypted space-thread message into an event, or nil for
    /// anything that isn't a well-formed spaceapps.* install/remove (a
    /// malformed or hostile blob folds to a no-op, never a crash).
    public static func event(_ blob: String, key: GroupKey) -> Event? {
        guard let w = try? key.decryptJSON(Wire.self, blob: blob),
              let type = w.type, type.hasPrefix("spaceapps."),
              let app = w.app, !app.isEmpty else { return nil }
        return Event(type: type, app: app, by: w.name ?? "",
                     ts: Int64(w.ts ?? 0), uid: w.uid ?? "")
    }

    /// Recompute the installed-apps list from the snapshot seed plus every
    /// event NEWER than the snapshot's horizon, in log order — the web's fold
    /// (addItem dedupes by id and keeps the original attribution; remove
    /// deletes). `events` is keyed by server message id; ids <= upTo are
    /// already inside the seed, so they're skipped (apps.js foldInto's
    /// `mid <= upTo` rule).
    public static func fold(seed: [Item], upTo: Int64, events: [Int64: Event]) -> [Item] {
        var apps = seed
        for (id, e) in events.sorted(by: { $0.key < $1.key }) {
            guard id > upTo, !e.app.isEmpty else { continue }
            switch e.type {
            case "spaceapps.add":
                if !apps.contains(where: { $0.id == e.app }) {
                    apps.append(Item(id: e.app, by: e.by, ts: e.ts, uid: e.uid))
                }
            case "spaceapps.remove":
                apps.removeAll { $0.id == e.app }
            default:
                break
            }
        }
        return apps
    }

    /// Decode the decrypted slot-"apps" snapshot into a seed. The registry is
    /// one app on the web ("installs" owns both the groupapps and spaceapps
    /// families), so new snapshots hold its state under "installs"; snapshots
    /// written before the unification used the per-family "spaceapps" key —
    /// read both, unified winning (apps.js seedThread's shim, mirrored).
    /// Tolerant by design — other apps' states share the blob and any of it
    /// may be missing.
    public static func parseSnapshot(_ json: Data) -> (seed: [Item], upTo: Int64)? {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
            return nil
        }
        let upTo = (root["upTo"] as? NSNumber)?.int64Value ?? 0
        let states = root["states"] as? [String: Any]
        let reg = (states?["installs"] ?? states?["spaceapps"]) as? [String: Any]
        let rows = reg?["apps"] as? [[String: Any]] ?? []
        let seed: [Item] = rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            return Item(id: id,
                        by: row["by"] as? String ?? "",
                        ts: (row["ts"] as? NSNumber)?.int64Value ?? 0,
                        uid: row["uid"] as? String ?? "")
        }
        return (seed, upTo)
    }
}
