package main

import "time"

// allocatePendingPaidSpace seeds a pay-first row the way the retired
// checkout-create did (entitlement 'pending', the chosen name parked for the
// claim), so the DRAINING claim path (billing.go) stays tested now that
// nothing in production mints these rows any more.
func (db *cloudDB) allocatePendingPaidSpace(callerID, requester, name string) (int64, error) {
	tx, err := db.sql.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	now := time.Now().Unix()
	res, err := tx.Exec(
		`INSERT INTO spaces(host, caller_id, requester, created_at, entitlement, pending_name) VALUES(NULL, ?, ?, ?, ?, ?)`,
		callerID, requester, now, entPending, name,
	)
	if err != nil {
		return 0, err
	}
	if _, err := tx.Exec(`INSERT INTO creates_log(created_at) VALUES(?)`, now); err != nil {
		return 0, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return 0, err
	}
	return id, tx.Commit()
}
