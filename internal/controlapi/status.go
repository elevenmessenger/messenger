package controlapi

import (
	"context"
	"database/sql"
	"time"
)

// ReadStatus reads the four facts the meter and the reaper decide from,
// out of one space's database — the counting half of Stats. Shared by
// controld (reading another space's file, read-only) and the space itself
// (its own report to the cloud), so both sides count the same way.
func ReadStatus(conn *sql.DB) (members, people int, setupComplete, hasContent bool, err error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := conn.QueryRowContext(ctx, "SELECT COUNT(*) FROM users").Scan(&members); err != nil {
		return 0, 0, false, false, err
	}
	// people is the billable head count: members who aren't agents — per-seat
	// billing must never charge for Claude or Eleven. Like the tombstone note
	// below, this reads OTHER instances' DB files, which may predate is_agent;
	// a failed count falls back to the full member count rather than erroring
	// the whole stats read.
	people = members
	var np int
	if err := conn.QueryRowContext(ctx, "SELECT COUNT(*) FROM users WHERE COALESCE(is_agent, 0) = 0").Scan(&np); err == nil {
		people = np
	}
	var v string
	switch err := conn.QueryRowContext(ctx, "SELECT value FROM config WHERE key='setup_complete'").Scan(&v); err {
	case nil, sql.ErrNoRows: // absent = never set up
	default:
		return 0, 0, false, false, err
	}
	// hasContent guards against a false positive: any message or thread means the
	// space was actually used, so it's never reaped no matter what setup_complete
	// says. EXISTS short-circuits, so this stays O(1) even on a large DB.
	// NB: delete tombstones (#581) count as "content" here. That's deliberate:
	// this runs against OTHER instances' DB files, which may predate the
	// tombstone_of column (filtering on it would error), and a tombstone means
	// someone really used the space — erring protective is the guard's job.
	var hasMsg, hasThread int
	if err := conn.QueryRowContext(ctx,
		"SELECT EXISTS(SELECT 1 FROM messages), EXISTS(SELECT 1 FROM threads)").Scan(&hasMsg, &hasThread); err != nil {
		return 0, 0, false, false, err
	}
	return members, people, v == "1", hasMsg == 1 || hasThread == 1, nil
}

// ---- trash purge -----------------------------------------------------------------
