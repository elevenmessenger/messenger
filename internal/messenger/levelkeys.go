package messenger

// 🤖 Getting a level's key to someone new in it.
//
// Only a person who already has the key can hand it on, wrapped to the other's
// public key. The member list (connections) only has people you share a chat
// with, so without this a level whose members had no chat in common could leave
// someone waiting for ever.

// tierNeeds answers with the public key of everyone in a level who has no copy
// of its key yet. Nothing else about them: no name, and no word of their chats.
// Only for someone in the level who has a copy to hand on (listTiers), who can
// already read who is in it.
func (db *DB) tierNeeds(tierID string) (map[string]string, error) {
	rows, err := db.sql.Query(`
		SELECT u.id, u.public_key FROM user_tiers m JOIN users u ON u.id = m.user_id
		WHERE m.tier_id = ? AND COALESCE(u.public_key, '') <> ''
		  AND NOT EXISTS (SELECT 1 FROM tier_keys k WHERE k.tier_id = m.tier_id AND k.user_id = m.user_id)`, tierID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var id, pub string
		if err := rows.Scan(&id, &pub); err != nil {
			return nil, err
		}
		out[id] = pub
	}
	return out, rows.Err()
}
