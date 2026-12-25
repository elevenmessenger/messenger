package messenger

import (
	"database/sql"
	"time"
)

// 🤖 Using an invite link.
//
// Someone can hold several unused links, because a lost one is made again. They
// all lead to the same place in the space, so once that person is in, the rest
// must stop working.

// joinTime is how long a browser gets to register its key after claiming a
// link. The two calls run back to back, so past this the join was cut short
// and another link may start it again.
const joinTime = 2 * time.Minute

// addsDevice is true for a link that carries its owner's own key: it's for
// someone who has already joined.
func (ki KeyInvite) addsDevice() bool { return ki.ThreadID == "" && ki.Wrapped != "" }

// spentSQL is whether someone is already in: they have a key, or a token that
// has connected, is in a saved list, or is still within joinTime. A bot never
// counts, because its operator makes its invite again when it loses its session.
const spentSQL = `SELECT COALESCE(u.is_agent, 0) = 0 AND (COALESCE(u.public_key, '') <> ''
	OR EXISTS (SELECT 1 FROM device_tokens d WHERE d.user_id = u.id
		AND (d.last_seen > 0 OR d.saved = 1 OR d.created_at > ?)))
	FROM users u WHERE u.id = ?`

type rowQuerier interface {
	QueryRow(query string, args ...any) *sql.Row
}

// spentInvite is true for a link whose person is already in, or is gone.
func spentInvite(q rowQuerier, ki KeyInvite) (bool, error) {
	if ki.addsDevice() {
		return false, nil
	}
	var spent bool
	err := q.QueryRow(spentSQL, time.Now().Add(-joinTime).Unix(), ki.UserID).Scan(&spent)
	if err == sql.ErrNoRows {
		return true, nil // a member used the other link and took their place
	}
	return spent, err
}

// openInvite is getKeyInvite for someone looking at a link: ok only while it
// can still be used.
func (db *DB) openInvite(id string) (KeyInvite, bool, error) {
	ki, found, err := db.getKeyInvite(id)
	if err != nil || !found || ki.Used || ki.Expired {
		return ki, false, err
	}
	spent, err := spentInvite(db.sql, ki)
	return ki, err == nil && !spent, err
}

// takeInviteTx marks a link used, or answers false if it can't be any more. It
// asks in the caller's transaction, so of two links opened together one works.
// ki.GrantsAdmin is read again too: the other link may just have used it up.
func takeInviteTx(tx *sql.Tx, ki *KeyInvite) (bool, error) {
	if spent, err := spentInvite(tx, *ki); err != nil || spent {
		return false, err
	}
	err := tx.QueryRow(`UPDATE key_invites SET used_at = ? WHERE id = ? AND used_at IS NULL
		RETURNING COALESCE(grants_admin, 0)`, time.Now().Unix(), ki.ID).Scan(&ki.GrantsAdmin)
	if err == sql.ErrNoRows {
		return false, nil // already claimed
	}
	if err != nil || ki.addsDevice() {
		return err == nil, err
	}
	// Anything left is from a join that was cut short. Its token goes, so that
	// only the browser joining now can register this person's key, and so do the
	// chat keys sealed to the key that was lost.
	for _, table := range []string{"device_tokens", "thread_keys"} {
		if _, err := tx.Exec("DELETE FROM "+table+` WHERE user_id = ?
			AND EXISTS (SELECT 1 FROM users WHERE id = ? AND COALESCE(is_agent, 0) = 0)`, ki.UserID, ki.UserID); err != nil {
			return false, err
		}
	}
	return true, nil
}
