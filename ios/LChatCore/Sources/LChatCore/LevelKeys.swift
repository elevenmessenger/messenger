import Foundation

// 🤖 Handing an access level's key on. Only somebody who has it can give it to
// the next person in the level, and until now only a browser did: in a space
// where everybody uses an app, somebody put in a level could wait for ever. The
// web's half is applyTiers in web/static/billingui.js.
//
// Never a new key: one is only made when an admin puts the first person in a
// level (AdminLevels.swift). And never to a key from a frame, which anybody could
// have made up: only to the one the space has for that person.
public struct LevelKeys {
    /// Somebody in one of our levels is waiting for its key, ours has come, or
    /// which levels we're in has changed. Each means reading them again.
    public static let frames = ["tier_key_nudge", "tier_key_granted", "tiers_changed"]

    /// Who is being given which level's key right now, by the key it's wrapped
    /// to, so that readings close together don't each send it. Someone taken out
    /// of a level and put back needs it again, so it's forgotten once it's there.
    /// One the space refused stays, or it would be sent at every reading.
    private var given: Set<String> = []

    struct Grant { let level: String, user: String, pub: String, key: Data }

    /// What's still to be handed on, going by a reading of the levels.
    mutating func due(_ rows: [TierRow], held: [String: String], people: [String: String]) -> [Grant] {
        var out: [Grant] = []
        for l in rows {
            guard let key = held[l.id].flatMap({ Data(base64urlEncoded: $0) }), key.count == 32 else { continue }
            for user in Set(l.members ?? []).subtracting(l.have ?? []).sorted() {
                // The member list only has people we share a chat with. The
                // server gives us the key of anyone else in the level.
                guard let pub = [people[user], l.needs?[user]].compactMap({ $0 }).first(where: { !$0.isEmpty }),
                      given.insert(l.id + " " + user + " " + pub).inserted else { continue }
                out.append(Grant(level: l.id, user: user, pub: pub, key: key))
            }
        }
        return out
    }

    mutating func finished(_ some: [Grant]) { for g in some { given.remove(g.level + " " + g.user + " " + g.pub) } }
}

extension ThreadStore {
    /// Asks for the ones we haven't got, and hands on the ones we have.
    func passOnLevelKeys(_ rows: [TierRow], held: [String: String], people: [RosterEntry], api: LChatAPI) {
        for l in rows where l.mine == true && (l.wrapped ?? "").isEmpty && !(l.have ?? []).isEmpty {
            Task { await api.nudgeTier(l.id) }
        }
        let due = levelKeys.due(rows, held: held, people: Dictionary(people.map { ($0.user_id, $0.public_key) }, uniquingKeysWith: { a, _ in a }))
        for (level, some) in Dictionary(grouping: due, by: \.level) {
            Task { [weak self] in
                let grants = await Task.detached(priority: .utility) {
                    some.compactMap { g in (try? ECIES.wrap(rawKey: g.key, recipientPubB64: g.pub)).map { ["user_id": g.user, "wrapped": $0] } }
                }.value
                guard !grants.isEmpty else { return }
                switch await api.adminChange("/api/tiers/\(LChatAPI.piece(level))/keys", ["token": api.token, "grants": grants]) {
                case .ok, .failed: self?.levelKeys.finished(some)
                case .refused, .invalid: break
                }
            }
        }
    }
}
