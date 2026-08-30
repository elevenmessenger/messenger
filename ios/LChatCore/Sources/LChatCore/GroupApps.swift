import Foundation

// 🤖 The native side of the web's `groupapps` registry (apps.js groupAppsApp):
// which mini-apps a GROUP chat has added is itself E2E fold state — encrypted
// groupapps.add / groupapps.remove events in the group's own log, seeded from
// the thread's encrypted slot-"apps" snapshot — so the server never learns
// which app (or that one) was added. This file is the pure, testable half:
// the catalog, the snapshot decode and the fold. ChatFeedModel feeds it.
public enum GroupApps {
    /// One added app, as the web folds it: the item id IS the app name, so
    /// re-adding is idempotent and a remove needs no lookup.
    public struct Item: Equatable, Identifiable, Sendable {
        public let id: String // the app name ("todo", "bookmarks", …)
        public var by: String
        public var ts: Int64  // ms, as stamped by the adder
        public init(id: String, by: String, ts: Int64) {
            self.id = id
            self.by = by
            self.ts = ts
        }
    }

    /// One groupapps.* wire event, keyed by its server message id so pages can
    /// fold in any arrival order and a recompute stays deterministic.
    public struct Event: Equatable, Sendable {
        public let type: String // "groupapps.add" | "groupapps.remove"
        public let app: String
        public let by: String
        public let ts: Int64
        public init(type: String, app: String, by: String, ts: Int64) {
            self.type = type
            self.app = app
            self.by = by
            self.ts = ts
        }
    }

    // The old 4-app `catalog` (and its `known` read-filter) collapsed into
    // AppRegistry (docs/native-apps.md phase 2): pickers render the
    // registry's groupApps, and the install read-filter is registry.known —
    // custom and member apps included, nothing hand-kept per app.

    /// Display titles for the CHAT PROJECTION only ("Ana added To-do to this
    /// chat") — AppChatProjection runs on detached fold paths and can't read
    /// the MainActor registry, so this nonisolated table stays until phase
    /// 5's projection queries retire it. Everything UI-facing reads
    /// AppRegistry instead.
    public static func title(_ id: String) -> String {
        let titles = [
            "todo": "To-do", "remind": "Reminders", "bookmarks": "Bookmarks",
            "vault": "Vault", "board": "Whiteboard", "poll": "Poll",
            "webhook-monitor": "Webhook Monitor", "agents": "Agents",
        ]
        return titles[id] ?? id
    }

    /// Recompute the added-apps list from the snapshot seed plus every event
    /// NEWER than the snapshot's horizon, in log order — the web's fold
    /// (addItem dedupes by id and keeps the original entry; remove deletes).
    /// `events` is keyed by server message id; ids <= upTo are already inside
    /// the seed, so they're skipped (apps.js foldInto's `mid <= upTo` rule).
    public static func fold(seed: [Item], upTo: Int64, events: [Int64: Event]) -> [Item] {
        var apps = seed
        for (id, e) in events.sorted(by: { $0.key < $1.key }) {
            guard id > upTo, !e.app.isEmpty else { continue }
            switch e.type {
            case "groupapps.add":
                if !apps.contains(where: { $0.id == e.app }) {
                    apps.append(Item(id: e.app, by: e.by, ts: e.ts))
                }
            case "groupapps.remove":
                apps.removeAll { $0.id == e.app }
            default:
                break
            }
        }
        return apps
    }

    /// Decode the decrypted slot-"apps" snapshot into a seed. The registry is
    /// one app on the web now ("installs" owns both the groupapps and
    /// spaceapps families), so new snapshots hold its state under "installs";
    /// snapshots written before the unification used the per-family
    /// "groupapps" key — read both, unified winning (apps.js seedThread's
    /// shim, mirrored; without the new key a current web client's snapshot
    /// seeds nothing here). Tolerant by design — other apps' states share the
    /// blob and any of it may be missing.
    public static func parseSnapshot(_ json: Data) -> (seed: [Item], upTo: Int64)? {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
            return nil
        }
        let upTo = (root["upTo"] as? NSNumber)?.int64Value ?? 0
        let states = root["states"] as? [String: Any]
        let ga = (states?["installs"] ?? states?["groupapps"]) as? [String: Any]
        let rows = ga?["apps"] as? [[String: Any]] ?? []
        let seed: [Item] = rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            return Item(id: id,
                        by: row["by"] as? String ?? "",
                        ts: (row["ts"] as? NSNumber)?.int64Value ?? 0)
        }
        return (seed, upTo)
    }
}
