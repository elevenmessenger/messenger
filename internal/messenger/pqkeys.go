package messenger

// 🤖 Members' ML-KEM-1024 public keys — step 2 of the post-quantum key-wrap
// migration (docs/pq-key-wrap.md). A member's ML-KEM public key sits beside
// their P-256 one, so a client can wrap thread keys to both (the hybrid
// format crypto.js / internal/e2ee / PQWrap.swift already read). The server
// stores and serves the public key only; the private seed lives on the
// member's devices and in their home backup, never here.
//
// Kept out of users / RosterEntry on purpose: db.go and server.go are on
// shrink-only line budgets (tools/file-budgets.mjs), and a separate table +
// endpoint keeps the roster wire format — which natives decode — untouched.
// Clients that wrap fetch GET /api/pqkeys beside the roster.
//
// Rules mirror the P-256 key's (setPubkey in server.go):
//   - set once per member; re-publishing the same key is a no-op, a DIFFERENT
//     key is a 409. When two of a member's devices race to mint one, the loser
//     takes the winner's seed from the home backup instead.
//   - the member must already have a P-256 key (the hybrid wrap needs both).
//   - each first publish is journalled as a 'pqkey' key-transparency event
//     (docs/tamper-evidence.md), so a server that swaps the key is caught by
//     the same monitors that watch 'join'.

import (
	"crypto/mlkem"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"lchat/internal/e2ee"
	"lchat/internal/httpjson"
)

// keyRoutes registers the identity-key endpoints. /api/pubkey's handler is
// still in server.go; its registration moved here so new key routes don't grow
// server.go's handler().
func (s *Server) keyRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /api/pubkey", s.setPubkey)
	mux.HandleFunc("POST /api/pqkey", s.setPQKey)
	mux.HandleFunc("GET /api/pqkeys", s.getPQKeys)
}

func (db *DB) migratePQKeys() error {
	_, err := db.sql.Exec(`CREATE TABLE IF NOT EXISTS user_pq_keys (
  user_id       TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  pq_public_key TEXT NOT NULL,
  created_at    INTEGER NOT NULL
)`)
	return err
}

var errPQKeyConflict = errors.New("a different post-quantum key is already registered")

// setUserPQKey records a member's ML-KEM public key once, journalling it in
// the same transaction so a keyed member can't be missing their KT event.
// Re-registering the identical key is a no-op; a different key is refused.
func (db *DB) setUserPQKey(userID, pub string) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var cur string
	err = tx.QueryRow("SELECT pq_public_key FROM user_pq_keys WHERE user_id = ?", userID).Scan(&cur)
	switch {
	case err == nil && cur == pub:
		return nil
	case err == nil:
		return errPQKeyConflict
	case !errors.Is(err, sql.ErrNoRows):
		return err
	}
	now := time.Now().Unix()
	if _, err := tx.Exec("INSERT INTO user_pq_keys(user_id, pq_public_key, created_at) VALUES(?, ?, ?)", userID, pub, now); err != nil {
		return err
	}
	if err := appendRosterEventTx(tx, now, "pqkey", userID, ktPubHash(pub)); err != nil {
		return err
	}
	return tx.Commit()
}

// pqPublicKeys returns every member's ML-KEM public key, by user id.
func (db *DB) pqPublicKeys() (map[string]string, error) {
	rows, err := db.sql.Query("SELECT user_id, pq_public_key FROM user_pq_keys")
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

// validPQPublicKey accepts exactly a base64url ML-KEM-1024 encapsulation key —
// crypto/mlkem rejects malformed ones (wrong length, out-of-range
// coefficients), so a client can't publish something no peer can wrap to.
func validPQPublicKey(b64 string) bool {
	raw, err := e2ee.B64uDecode(b64)
	if err != nil {
		return false
	}
	_, err = mlkem.NewEncapsulationKey1024(raw)
	return err == nil
}

func (s *Server) setPQKey(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 8<<10)
	var body struct {
		Token       string `json:"token"`
		PQPublicKey string `json:"pq_public_key"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	if !s.tokenOK(body.Token) {
		httpjson.Error(w, http.StatusForbidden, "not a member")
		return
	}
	uid, ok := s.db.deviceTokenUser(body.Token)
	if !ok {
		httpjson.Error(w, http.StatusForbidden, "no user for token")
		return
	}
	if s.db.userPublicKey(uid) == "" {
		httpjson.Error(w, http.StatusConflict, "publish a public key first")
		return
	}
	if !validPQPublicKey(body.PQPublicKey) {
		httpjson.Error(w, http.StatusBadRequest, "bad post-quantum key")
		return
	}
	switch err := s.db.setUserPQKey(uid, body.PQPublicKey); {
	case errors.Is(err, errPQKeyConflict):
		httpjson.Error(w, http.StatusConflict, err.Error())
	case err != nil:
		httpjson.Error(w, http.StatusInternalServerError, "could not save key")
	default:
		httpjson.Write(w, http.StatusOK, map[string]bool{"ok": true})
	}
}

// getPQKeys serves ML-KEM public keys ({"keys": {uid: key}}) for exactly the
// people the caller's roster shows (getRoster in server.go): their connections
// plus themselves, or everyone for a vetted bot. A wider answer would leak the
// user ids of members a person isn't connected to.
func (s *Server) getPQKeys(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if !s.tokenOK(token) {
		httpjson.Error(w, http.StatusForbidden, "not a member")
		return
	}
	uid, ok := s.db.deviceTokenUser(token)
	if !ok {
		httpjson.Write(w, http.StatusOK, map[string]any{"keys": map[string]string{}})
		return
	}
	var visible []RosterEntry
	var err error
	if s.db.isVettedAgent(uid) {
		visible, err = s.db.roster()
	} else {
		visible, err = s.db.connections(uid)
	}
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "could not load keys")
		return
	}
	all, err := s.db.pqPublicKeys()
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "could not load keys")
		return
	}
	keys := map[string]string{}
	if k, ok := all[uid]; ok {
		keys[uid] = k
	}
	for _, e := range visible {
		if k, ok := all[e.UserID]; ok {
			keys[e.UserID] = k
		}
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"keys": keys})
}
