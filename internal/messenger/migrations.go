package messenger

// 🤖 migrateMore runs at the end of migrate() (db.go). It's the seam for new
// additive migrations, so they land in their own files instead of growing
// db.go, which is on a shrink-only line budget (tools/file-budgets.mjs).
// Each step must be idempotent, like everything in migrate().
func (db *DB) migrateMore() error {
	// Older push/APNs rows stored the session token in clear; replace it with its
	// hash and scrub the plaintext so a stolen DB yields no live credentials.
	if err := db.backfillPushTokenHashes(); err != nil {
		return err
	}
	return db.migratePQKeys() // pqkeys.go
}
