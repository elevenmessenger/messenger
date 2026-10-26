import CryptoKit
import Foundation

// 🤖 Removing a device so it STICKS — the native half of the web's removal
// (home/web/static/devicekey.js § removal; home/devicesessions.go;
// docs/accounts-and-recovery.md § Removing a device). Three parts:
//
// - the pure contract (vector-tested against
//   home/test/device-removal.vectors.json): the encrypted tombstone in the
//   vault, obj.removedDevices[<id>] = epoch ms, in force while it's at least
//   as new as the device's own `added`; and the device-session derivation
//   (revokeKey / tag) home hashes to find a removed device's sessions;
// - HomeRemoval: what THIS device does when it hears it was removed — home
//   answered a call with a 401 carrying X-Eleven-Session: removed, or the
//   vault it opened with its cached DEK carries its tombstone. It forgets its
//   device key and the cached DEK and signs out of home. Its spaces STAY on
//   the device (it isn't removed from them); they just stop syncing until a
//   device you already use approves it again;
// - the "Your devices" model both apps show (HomeDevicesModel).
//
// Not cryptographic revocation: a removed device that copied the DEK can
// still open blobs sealed under it until the DEK rotates (a follow-up). The
// removal signs it out and makes the apps forget.
public enum HomeDeviceRemoval {
    /// Tombstones kept per vault, newest first (devicekey.js MAX_TOMBSTONES).
    public static let maxTombstones = 20

    // ---- the device-session derivation -----------------------------------------

    /// SHA-256("eleven-home-device-revoke-v1" ‖ rawDEK ‖ utf8(deviceId)),
    /// base64url — what a remover presents to sign that device out.
    public static func revokeKey(dek: SymmetricKey, deviceID: String) -> String {
        var h = SHA256()
        h.update(data: Data("eleven-home-device-revoke-v1".utf8))
        dek.withUnsafeBytes { h.update(bufferPointer: $0) }
        h.update(data: Data(deviceID.utf8))
        return Data(h.finalize()).base64urlEncodedString()
    }

    /// SHA-256("eleven-home-device-tag-v1" ‖ revokeKey), base64url — what a
    /// device binds its home session to.
    public static func sessionTag(revokeKeyB64: String) -> String {
        var h = SHA256()
        h.update(data: Data("eleven-home-device-tag-v1".utf8))
        h.update(data: Data(base64urlEncoded: revokeKeyB64) ?? Data())
        return Data(h.finalize()).base64urlEncodedString()
    }

    // ---- the tombstone (pure, over the raw vault object) ---------------------------

    static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    static func tombstones(_ obj: [String: Any]) -> [String: Double] {
        var out: [String: Double] = [:]
        for (id, v) in (obj["removedDevices"] as? [String: Any]) ?? [:] {
            if let ts = number(v), ts > 0 { out[id] = ts }
        }
        return out
    }

    /// Has this device id been removed (and not re-added since)?
    public static func isTombstoned(obj: [String: Any], id: String) -> Bool {
        guard let ts = tombstones(obj)[id] else { return false }
        let added = number(((obj["devices"] as? [String: Any])?[id] as? [String: Any])?["added"]) ?? 0
        return ts >= added
    }

    static func capped(_ map: [String: Double]) -> [String: Double] {
        let rows = map.filter { HomeDeviceKey.validID($0.key) && $0.value > 0 }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(maxTombstones)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0.value) })
    }

    static func setting(_ obj: [String: Any], tombstones map: [String: Double]) -> [String: Any] {
        var obj = obj
        let c = capped(map)
        if c.isEmpty { obj.removeValue(forKey: "removedDevices") } else { obj["removedDevices"] = c }
        return obj
    }

    /// The removal edit: the device's wrap and label go, a tombstone stays.
    /// Every other entry and field rides through.
    public static func withRemovedDevice(obj: [String: Any], keys: [String: String], id: String,
                                         now: Double) -> (obj: [String: Any], keys: [String: String]) {
        var keys = keys
        keys.removeValue(forKey: HomeDeviceKey.entryName(id))
        // Labels follow the wraps (devicekey.js pruneDeviceMeta): a label
        // whose wrap is gone goes too.
        var obj = obj
        let devices = ((obj["devices"] as? [String: Any]) ?? [:]).filter {
            HomeDeviceKey.validID($0.key) && keys[HomeDeviceKey.entryName($0.key)] != nil
        }
        if devices.isEmpty { obj.removeValue(forKey: "devices") } else { obj["devices"] = devices }
        var t = tombstones(obj)
        t[id] = now
        return (setting(obj, tombstones: t), keys)
    }

    /// An explicit unlock clears this device's tombstone (the caller then
    /// re-adds its wrap with a fresh `added`).
    public static func withoutTombstone(obj: [String: Any], id: String) -> [String: Any] {
        var t = tombstones(obj)
        t.removeValue(forKey: id)
        return setting(obj, tombstones: t)
    }

    // ---- "Your devices" rows (devicekey.js listUnlockDevices) --------------------------

    public struct Row: Identifiable, Equatable {
        public let id: String
        public let label: String
        public let added: Double // epoch ms; 0 = unknown
        public let current: Bool
    }

    /// The devices whose own wrap is in the keys map (the source of truth);
    /// obj.devices only names them. Oldest first.
    public static func rows(obj: [String: Any], keys: [String: String], currentID: String) -> [Row] {
        let meta = (obj["devices"] as? [String: Any]) ?? [:]
        return keys.keys.compactMap { HomeDeviceKey.deviceID(of: $0) }.map { id in
            let m = meta[id] as? [String: Any]
            let label = (m?["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "A browser"
            return Row(id: id, label: label, added: number(m?["added"]) ?? 0, current: id == currentID)
        }
        .sorted { $0.added != $1.added ? $0.added < $1.added : $0.id < $1.id }
    }
}

// ---- this device, removed ----------------------------------------------------------------

public enum HomeRemoval {
    /// The header home puts on a revoked token's 401.
    static let header = "X-Eleven-Session"

    public static func isRemoved(_ resp: URLResponse?) -> Bool {
        guard let http = resp as? HTTPURLResponse, http.statusCode == 401 else { return false }
        return http.value(forHTTPHeaderField: header) == "removed"
    }

    /// HomeClient calls this on a removed 401: act only when the refused
    /// token is still this device's session (a stale call from a previous
    /// sign-in must not sign out the current one).
    static func heard(_ resp: URLResponse?, token: String) {
        guard isRemoved(resp), let cur = HomeSessionStore.load(), cur.token == token else { return }
        signOutRemoved()
    }

    /// Forget everything that let this device into the saved list — its
    /// device key, the cached DEK, the home session — and leave a note the
    /// UI shows until the next sign-in. Spaces on the device are untouched.
    public static func signOutRemoved() {
        HomeDeviceKey.forget()
        HomePush.forget() // home dropped the registration with the session
        UserDefaults.standard.set(true, forKey: noticeKey)
        HomeSessionStore.clear() // posts didChange — every surface follows
    }

    static var noticeKey: String { "lchat.home.removed" + HomeBase.storageSuffix }

    /// "This iPhone was removed from your Eleven account" — shown until the
    /// next sign-in (or dismissed).
    public static var wasRemoved: Bool { UserDefaults.standard.bool(forKey: noticeKey) }

    public static func clearNotice() {
        guard wasRemoved else { return }
        UserDefaults.standard.removeObject(forKey: noticeKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: HomeSessionStore.didChange, object: nil)
        }
    }

    /// The notice's words, naming the device ("This iPhone", "This Mac").
    public static func notice(deviceNoun: String = HomeDeviceKey.deviceNoun) -> String {
        "This \(deviceNoun) was removed from your Eleven account. Its spaces stay here, but they won’t sync until you sign in and approve it from a device you already use."
    }

    /// The confirmation's words for removing another device.
    public static func confirmMessage() -> String {
        "It will be signed out of Eleven and need approving again to open your spaces. Spaces already on it stay until they’re signed out there."
    }
}
