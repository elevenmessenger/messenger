package messenger

// 🤖 Who in an access level is told about whom (listTiers).

// tierPayingIDs is everyone Stripe will charge again for this level, so an admin
// can be told that it stops before they take someone out or delete the level.
// Not somebody who paid once, or who has cancelled and is seeing out what they
// paid for. A level that's no longer for sale can still have some.
func (db *DB) tierPayingIDs(tierID string) ([]string, error) {
	return db.idColumn("SELECT user_id FROM user_tiers WHERE tier_id = ? AND COALESCE(ext_sub, '') != '' AND COALESCE(lifetime, 0) = 0 AND status != 'canceled'", tierID)
}

// publicTierMemberIDs is the member list an OUTSIDER may see: all for 'shown',
// none for 'hidden', the opted-in subset for 'user'.
func (db *DB) publicTierMemberIDs(tierID, visibility string) ([]string, error) {
	switch visibility {
	case "hidden":
		return []string{}, nil
	case "user":
		return db.idColumn("SELECT user_id FROM user_tiers WHERE tier_id = ? AND COALESCE(visible, 1) = 1", tierID)
	default: // shown
		return db.tierMemberIDs(tierID)
	}
}
