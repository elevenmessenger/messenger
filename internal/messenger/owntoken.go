package messenger

import (
	"database/sql"
	"encoding/json"
	"net/http"
	"time"

	"lchat/internal/httpjson"
	"lchat/internal/tokens"
)

// 🤖 Every browser gets a token of its own.
//
// A member's saved list (on their Eleven account) holds a token for this
// space, and a browser that restores the space from the list starts out with
// that very token. Signing out there used to cancel it, and with it the list
// and every other browser restored from it. So a browser holding the list's
// token asks for its own (web/static/owntoken.js) and leaves the list's alone.
//
// A token someone says is in a list is marked `saved`, and from then on only
// removing the member ends it: signing out never does. The server can't see
// the list, so it takes the browser's word. That gives away nothing: whoever
// holds a token could already add a device with it.

const (
	// ownTokenLabel marks the tokens handed out here, which are the ones a
	// private window or a cleared browser leaves behind.
	ownTokenLabel = "own"
	// maxOwnTokens is how many of those a member may hold. Past it, ones that
	// haven't been used for tokenIdle go; if none has, the browser is refused
	// and carries on with the list's token.
	maxOwnTokens = 10
	// tokenIdle is how long after its last connection a token stops counting
	// as a device someone uses.
	tokenIdle = 90 * 24 * time.Hour
)

// postOwnToken (POST /api/device/token {token, used}) swaps the saved list's
// token for one that is the caller's alone. used: the caller has been
// connecting with the old one itself, so those connections aren't a sign of
// another device.
func (s *Server) postOwnToken(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
		Used  bool   `json:"used"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.db.deviceTokenUser(body.Token)
	if !ok {
		httpjson.Error(w, http.StatusForbidden, "not a member")
		return
	}
	tok, err := s.db.mintOwnToken(uid, body.Token, body.Used, time.Now())
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if tok == "" {
		httpjson.Error(w, http.StatusTooManyRequests, "too many devices")
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"token": tok})
}

// signout ends the caller's own device token (sign out on this device) and drops
// its push subscriptions. Other devices keep working; the key survives on them.
// The saved list's token is kept: it's how the member gets back in.
func (s *Server) signout(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
		// Saved: this browser never got a token of its own, so the one it's
		// signing out with is the list's.
		Saved bool `json:"saved"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	// Token-gate like every data endpoint; an unknown token has nothing to revoke, so
	// treat it as already signed out (idempotent) rather than acting on it.
	if !s.tokenOK(body.Token) {
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
		return
	}
	kept, err := s.db.endDeviceToken(body.Token, body.Saved)
	_ = s.db.deleteSubscriptionsForToken(body.Token)
	if !kept {
		// An iPhone restored from the same list may be using this token, and
		// only registers for notifications again when it's next opened.
		_ = s.db.deleteAPNsTokensForToken(body.Token)
	}
	if !kept && err == nil {
		s.hub.dropToken(body.Token) // another tab, still open
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// meOrRefuse is whose token this is, or else it answers. Apps and browsers
// take "not a member" from /api/me as the space having signed them out, and say
// so, so it's only said when the token really isn't there, not when the read
// failed.
func (s *Server) meOrRefuse(w http.ResponseWriter, token string) (string, bool) {
	var uid string
	switch err := s.db.sql.QueryRow("SELECT user_id FROM device_tokens WHERE token_hash = ?", tokens.Hash(token)).Scan(&uid); err {
	case nil:
		return uid, true
	case sql.ErrNoRows:
		httpjson.Error(w, http.StatusForbidden, "not a member")
	default:
		httpjson.Error(w, http.StatusServiceUnavailable, "db error")
	}
	return "", false
}

// mintOwnToken marks `from` as the saved list's and returns a new token for the
// same member, or "" when they hold too many. In one transaction, so `from` is
// never left unmarked beside a browser that has moved off it.
func (db *DB) mintOwnToken(userID, from string, used bool, now time.Time) (string, error) {
	tok, err := tokens.New()
	if err != nil {
		return "", err
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	// Marked even if the mint is then refused: it's in the list either way.
	if _, err := tx.Exec("UPDATE device_tokens SET saved = 1, last_seen = CASE WHEN ? THEN 0 ELSE last_seen END WHERE token_hash = ?",
		used, tokens.Hash(from)); err != nil {
		return "", err
	}
	idle := idleSince(now)
	const own = "user_id = ? AND label = ? AND saved = 0"
	var held int
	if err := tx.QueryRow("SELECT COUNT(*) FROM device_tokens WHERE "+own, userID, ownTokenLabel).Scan(&held); err != nil {
		return "", err
	}
	if held >= maxOwnTokens {
		for _, table := range []string{"push_subscriptions", "device_tokens"} {
			if _, err := tx.Exec("DELETE FROM "+table+" WHERE token_hash IN (SELECT token_hash FROM device_tokens WHERE "+own+" AND last_seen < ?)",
				userID, ownTokenLabel, idle); err != nil {
				return "", err
			}
		}
		if err := tx.QueryRow("SELECT COUNT(*) FROM device_tokens WHERE "+own, userID, ownTokenLabel).Scan(&held); err != nil {
			return "", err
		}
		if held >= maxOwnTokens {
			return "", tx.Commit()
		}
	}
	if _, err := tx.Exec("INSERT INTO device_tokens(token_hash, user_id, label, created_at, last_seen) VALUES(?, ?, ?, ?, ?)",
		tokens.Hash(tok), userID, ownTokenLabel, now.Unix(), now.Unix()); err != nil {
		return "", err
	}
	return tok, tx.Commit()
}

// endDeviceToken signs a token out. kept: it belongs to the saved list, so it
// stays valid and only stops counting as a device.
func (db *DB) endDeviceToken(token string, saved bool) (kept bool, err error) {
	hash := tokens.Hash(token)
	res, err := db.sql.Exec("UPDATE device_tokens SET saved = 1, last_seen = 0 WHERE token_hash = ? AND (saved = 1 OR ?)", hash, saved)
	if err != nil {
		return false, err
	}
	if n, _ := res.RowsAffected(); n > 0 {
		return true, nil
	}
	_, err = db.sql.Exec("DELETE FROM device_tokens WHERE token_hash = ?", hash)
	return false, err
}

// tokenSeen notes a connection, at most once a day per token.
func (db *DB) tokenSeen(token string) {
	now := time.Now()
	_, _ = db.sql.Exec("UPDATE device_tokens SET last_seen = ? WHERE token_hash = ? AND last_seen < ?",
		now.Unix(), tokens.Hash(token), now.Add(-24*time.Hour).Unix())
}

// inUseSQL is whether a token, device_tokens d, counts as a device someone uses;
// its one argument is idleSince. The saved list's token counts only while something
// connects with it, which is an app restored from the list; apps don't sign out
// here, so they can share it, and several sharing it count as one. A browser
// that was cleared, or a private window that was closed, can't be told from one
// that is merely shut, so it counts until it has been idle for tokenIdle.
// last_seen 0 on an ordinary token: it hasn't connected since the column was
// added, so there's nothing to say it's gone.
const inUseSQL = "(d.last_seen >= ? OR (d.saved = 0 AND d.last_seen = 0))"

func idleSince(now time.Time) int64 { return now.Add(-tokenIdle).Unix() }

// devicesInUse is the number of devices a member is told they have: the caller's
// and every other one in use.
func (db *DB) devicesInUse(userID, caller string) int {
	var n int
	db.sql.QueryRow("SELECT COUNT(*) FROM device_tokens d WHERE d.user_id = ? AND (d.token_hash = ? OR "+inUseSQL+")",
		userID, tokens.Hash(caller), idleSince(time.Now())).Scan(&n)
	return n
}

// keyOnlyHere is whether there is no sign that the member's key is anywhere but
// with this caller, which is told that signing out would lose their chats. So
// anything that could have the key counts, however long ago it was last seen:
// another token, this one if it's in a saved list, or a link for adding a
// device that nobody has opened (they may have kept it as their way back in).
func (db *DB) keyOnlyHere(userID, caller string) bool {
	var elsewhere bool
	err := db.sql.QueryRow(`SELECT
		EXISTS (SELECT 1 FROM device_tokens WHERE user_id = ? AND (token_hash <> ? OR saved = 1))
		OR EXISTS (SELECT 1 FROM key_invites WHERE user_id = ? AND wrapped <> '' AND used_at IS NULL
			AND (expires_at IS NULL OR expires_at > ?))`,
		userID, tokens.Hash(caller), userID, time.Now().Unix()).Scan(&elsewhere)
	return err == nil && !elsewhere
}
