package messenger

import (
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"lchat/internal/httpjson"
)

// 🤖 Who is an admin: checking it, and changing it.
//
// The role is permission only. Making someone an admin gives them no key, and
// the server holds none to give. They can read later reports because each
// reporter's own app locks a copy to every admin on the roster, and the role
// is what puts them on that list (role_changed below tells open apps to look
// again). Earlier reports stay locked to whoever was an admin at the time.
//
// Every admin call asks for the role afresh, so losing it takes effect on the
// next one, on every device. Two things outlive it and are dealt with here:
//
//   - An unused admin invite they made. Whoever holds the link becomes an
//     admin, and that could be them. It turns into an ordinary invite.
//   - The space's admin token, the one in the /admin#token= link. It isn't
//     anybody's in particular, so someone who has kept it can still use it.

var (
	errNotAdmin  = errors.New("not an admin")
	errLastAdmin = errors.New("last admin")
	errNotJoined = errors.New("not joined")
	errBotAdmin  = errors.New("bots can't be admins")
)

func (s *Server) requireAdmin(w http.ResponseWriter, r *http.Request) bool {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if strings.HasPrefix(h, p) {
		bearer := strings.TrimSpace(strings.TrimPrefix(h, p))
		// Two ways in: the admin token (break-glass / provisioning), or a member's
		// own device token when their user holds the admin role — so the in-app
		// admin surface works with the session it already has. Either way this is
		// authorisation only; no key material rides on it.
		if s.db.checkAdmin(bearer) {
			return true
		}
		if uid, ok := s.db.deviceTokenUser(bearer); ok && s.db.userRole(uid) == "admin" {
			return true
		}
	}
	httpjson.Error(w, http.StatusUnauthorized, "admin auth required")
	return false
}

// adminActor resolves who performed an admin action for the audit log: the
// admin member's uid when the bearer is a device token, else "console" (the
// break-glass admin token has no member identity).
func (s *Server) adminActor(r *http.Request) string {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if strings.HasPrefix(h, p) {
		if uid, ok := s.db.deviceTokenUser(strings.TrimSpace(strings.TrimPrefix(h, p))); ok {
			return uid
		}
	}
	return "console"
}

// setRole makes someone an admin or stops them being one: {"role": "admin"} or
// {"role": "member"}. Asking for the role they have is fine and does nothing.
func (s *Server) setRole(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	var body struct {
		Role string `json:"role"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil || (body.Role != "admin" && body.Role != "member") {
		httpjson.Error(w, http.StatusBadRequest, "bad role")
		return
	}
	uid := r.PathValue("id")
	changed, err := s.db.changeRole(s.adminActor(r), uid, body.Role == "admin")
	switch err {
	case nil:
	case errNotAdmin:
		httpjson.Error(w, http.StatusUnauthorized, "admin auth required")
		return
	case errLastAdmin, errNotJoined:
		httpjson.Error(w, http.StatusConflict, err.Error())
		return
	case errBotAdmin:
		httpjson.Error(w, http.StatusBadRequest, err.Error())
		return
	case sql.ErrNoRows:
		httpjson.Error(w, http.StatusNotFound, "no such user")
		return
	default:
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if changed {
		out, _ := json.Marshal(map[string]any{"type": "role_changed", "user_id": uid})
		s.hub.broadcast <- outbound{data: out}
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "changed": changed})
}

// changeRole does it in one transaction, and there is one database connection,
// so of two requests that arrive together the second sees what the first did.
// That's why the caller is checked again here: they may have just been removed
// as an admin by the person they're removing.
func (db *DB) changeRole(actor, uid string, admin bool) (bool, error) {
	tx, err := db.sql.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	if actor != "console" {
		if is, err := isAdminTx(tx, actor); err != nil {
			return false, err
		} else if !is {
			return false, errNotAdmin
		}
	}
	var bot bool
	if err := tx.QueryRow("SELECT COALESCE(is_agent, 0) <> 0 FROM users WHERE id = ?", uid).Scan(&bot); err != nil {
		return false, err // sql.ErrNoRows: nobody by that id
	}
	is, err := isAdminTx(tx, uid)
	if err != nil || is == admin {
		return false, err
	}
	role, action := "member", "admin.removed"
	if admin {
		role, action = "admin", "admin.added"
		if bot {
			return false, errBotAdmin
		}
		if joined, err := hasJoinedTx(tx, uid); err != nil {
			return false, err
		} else if !joined {
			return false, errNotJoined
		}
	} else if err := losingAdminTx(tx, uid); err != nil {
		return false, err
	}
	if err := setUserRoleTx(tx, uid, role); err != nil {
		return false, err
	}
	// In the same transaction: this one never happens without a line saying so.
	if _, err := tx.Exec("INSERT INTO audit_log(ts, actor_id, action, subject_id) VALUES(?, ?, ?, ?)",
		time.Now().Unix(), actor, action, uid); err != nil {
		return false, err
	}
	return true, tx.Commit()
}

func isAdminTx(tx *sql.Tx, uid string) (bool, error) {
	var n int
	err := tx.QueryRow("SELECT COUNT(*) FROM users WHERE id = ? AND role = 'admin'", uid).Scan(&n)
	return n > 0, err
}

// losingAdminTx runs before anyone stops being an admin, by losing the role or
// by being removed from the space. It refuses the last one, and turns their
// unused admin invites into ordinary ones. Invites from before their maker was
// kept are included, since they may be this person's. It does nothing for
// someone who isn't an admin.
func losingAdminTx(tx *sql.Tx, uid string) error {
	if is, err := isAdminTx(tx, uid); err != nil || !is {
		return err
	}
	var others int
	if err := tx.QueryRow("SELECT COUNT(*) FROM users WHERE role = 'admin' AND id <> ?", uid).Scan(&others); err != nil {
		return err
	}
	if others == 0 {
		return errLastAdmin
	}
	_, err := tx.Exec("UPDATE key_invites SET grants_admin = 0 WHERE used_at IS NULL AND grants_admin = 1 AND admin_by IN (?, '')", uid)
	return err
}

// setInviteGrantsAdmin marks an unclaimed invite as one that makes its claimer
// an admin. Its maker is asked for again, in case they've just lost the role.
func (db *DB) setInviteGrantsAdmin(id, maker string) error {
	_, err := db.sql.Exec(`UPDATE key_invites SET grants_admin = 1, admin_by = ? WHERE id = ? AND used_at IS NULL
		AND (? = 'console' OR EXISTS (SELECT 1 FROM users WHERE id = ? AND role = 'admin'))`, maker, id, maker, maker)
	return err
}

// setInviteGives writes what an invite gives besides a way in: the admin role,
// an access level, or neither. One made again for someone who hasn't used
// theirs gives what the unused ones do, whether or not the caller says so.
// Whoever makes it answers for it from then on: undoing them as an admin makes
// it an ordinary invite, because they're the one who has the new link.
func (db *DB) setInviteGives(id, userID string, admin bool, tierID, maker string) error {
	if !db.hasJoined(userID) {
		var wasAdmin bool
		var wasTier string
		if err := db.sql.QueryRow(`SELECT COALESCE(MAX(grants_admin), 0), COALESCE(MAX(tier_id), '') FROM key_invites
			WHERE user_id = ? AND id <> ? AND used_at IS NULL`, userID, id).Scan(&wasAdmin, &wasTier); err != nil {
			return err
		}
		admin = admin || wasAdmin
		if tierID == "" {
			tierID = wasTier
		}
	}
	if admin {
		if err := db.setInviteGrantsAdmin(id, maker); err != nil {
			return err
		}
	}
	if tierID != "" {
		return db.setInviteTier(id, tierID)
	}
	return nil
}

// spentInvite is true for an unused invite whose person came in by another
// link. It would let whoever has it in as them, or make them an admin. A link
// that adds a device carries their key (Wrapped) and is for someone who has
// joined; a bot's may be made again at any time.
func (db *DB) spentInvite(ki KeyInvite) bool {
	return (ki.ThreadID != "" || ki.Wrapped == "" && !db.isAgent(ki.UserID)) && db.hasJoined(ki.UserID)
}

// keepAdminCopies drops the sealed copies meant for people who aren't admins,
// and refuses when that leaves none. The sender's page may not have heard yet
// that someone stopped being an admin, and that mustn't lose their report.
func (s *Server) keepAdminCopies(w http.ResponseWriter, blobs map[string]string) bool {
	for id := range blobs {
		if s.db.userRole(id) != "admin" {
			delete(blobs, id)
		}
	}
	if len(blobs) == 0 {
		httpjson.Error(w, http.StatusBadRequest, "bad blobs")
		return false
	}
	return true
}

// adminUserIDs returns the ids of every role-admin — the recipients of
// changelog announcements (announce.go).
func (db *DB) adminUserIDs() ([]string, error) {
	rows, err := db.sql.Query("SELECT id FROM users WHERE COALESCE(role, 'member') = 'admin'")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// adminCount reports how many members hold the admin role. Removed users are
// hard-deleted rows, so this is the live count — 1 means the caller (if admin)
// holds the only admin key on the instance.
func (db *DB) adminCount() int {
	var n int
	db.sql.QueryRow("SELECT COUNT(*) FROM users WHERE role = 'admin'").Scan(&n)
	return n
}

// adoptAdminInvite claims an admin-granting invite on an existing member's
// account, promoting them to admin without creating a new user. Also marks
// setup_complete=true since the adopter is not a fresh first-time user.
// Returns ok=false (no error) if the invite is unknown, used, expired, or has invalid claim secret.
func (db *DB) adoptAdminInvite(inviteID, existingUserID, claimSecret string) (bool, error) {
	ki, found, err := db.getKeyInvite(inviteID)
	if err != nil || !found || ki.Used || ki.Expired || !ki.GrantsAdmin || db.spentInvite(ki) {
		return false, err
	}
	if !validClaimSecret(ki.ClaimHash, claimSecret) {
		return false, nil
	}
	// Mark the invite as used, promote the user to admin, and mark setup complete
	// (since existing members should not see the setup flow).
	tx, err := db.sql.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	res, err := tx.Exec("UPDATE key_invites SET used_at = ? WHERE id = ? AND used_at IS NULL AND grants_admin = 1", time.Now().Unix(), inviteID)
	if err != nil {
		return false, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return false, nil // already claimed, or its maker stopped being an admin
	}
	// The invite has done its work, so another link to it mustn't do it again.
	if _, err := tx.Exec("UPDATE key_invites SET grants_admin = 0 WHERE user_id = ? AND used_at IS NULL", ki.UserID); err != nil {
		return false, err
	}
	if err := setUserRoleTx(tx, existingUserID, "admin"); err != nil {
		return false, err
	}
	// Mark setup as complete so existing members don't see the setup flow.
	if err := setConfigTx(tx, "setup_complete", "1"); err != nil {
		return false, err
	}
	return true, tx.Commit()
}
