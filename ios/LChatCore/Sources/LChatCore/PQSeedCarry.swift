import Foundation

// 🤖 Carrying a member's post-quantum seed (`SavedInstance.userPqPriv`)
// through re-saves without losing it — step 3 of the post-quantum key-wrap
// migration (docs/pq-key-wrap.md). The seed is optional and newer than most
// copies of a member's credentials: an old vault entry, or another device on
// an older build, holds the same identity and no seed. A plain overwrite with
// such a copy would silently drop the seed this device holds.
//
// "Same identity" means the same P-256 keypair. The device token is NOT part
// of it: each of a member's devices signs in with its own token, and the
// vault entry carries whichever device saved last. The web (home/web/static/
// pqcarry.js) and Go (internal/client/pqseed.go) twins use the same rule.

extension SavedInstance {
    /// Whether `other` holds the same P-256 identity (keypair, not token).
    public func sameIdentity(as other: SavedInstance) -> Bool {
        !userPriv.isEmpty && userPub == other.userPub && userPriv == other.userPriv
    }

    /// This instance with `prev`'s post-quantum seed copied in, when both are
    /// the same identity and only `prev` has a seed. Otherwise unchanged.
    public func keepingSeed(from prev: SavedInstance?) -> SavedInstance {
        guard let prev, let seed = prev.userPqPriv, !seed.isEmpty,
              (userPqPriv ?? "").isEmpty, sameIdentity(as: prev) else { return self }
        var out = self
        out.userPqPriv = seed
        return out
    }
}

enum PQSeedCarry {
    /// Patches a raw vault `credentials` object with this device's seed, before
    /// the identity fields are overwritten (HomeSync.patchedVault). This
    /// device's seed wins. Without one, the vault's seed stays only if it
    /// belongs to the same identity; a seed left over from a different keypair
    /// is dropped rather than paired with the wrong key.
    static func patch(_ creds: inout [String: Any], with inst: SavedInstance) {
        if let seed = inst.userPqPriv, !seed.isEmpty {
            creds["userPqPriv"] = seed
            return
        }
        let sameKey = (creds["userPub"] as? String) == inst.userPub
            && (creds["userPriv"] as? String) == inst.userPriv
        if !sameKey { creds.removeValue(forKey: "userPqPriv") }
    }
}
