package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

// defaultGroupName is used until an admin sets one.
const defaultGroupName = "lchat"

// getGroupName returns the chat's display name (used as the PWA/app name, page
// title, and chat header), falling back to a default until an admin sets one.
func (db *DB) getGroupName() string {
	v, ok, _ := db.getConfig("group_name")
	if !ok || strings.TrimSpace(v) == "" {
		return defaultGroupName
	}
	return v
}

func (db *DB) setGroupName(name string) error {
	return db.setConfig("group_name", name)
}

// DB wraps the SQLite connection. Note: the server never stores message
// plaintext or any encryption key. Messages live here only as opaque
// ciphertext blobs produced by the browser.
type DB struct{ sql *sql.DB }

func openDB(path string) (*DB, error) {
	d, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	// One writer at a time keeps WAL happy and avoids "database is locked".
	d.SetMaxOpenConns(1)
	for _, p := range []string{
		"PRAGMA journal_mode=WAL",
		"PRAGMA busy_timeout=5000",
		"PRAGMA synchronous=NORMAL",
		"PRAGMA foreign_keys=ON",
	} {
		if _, err := d.Exec(p); err != nil {
			return nil, err
		}
	}
	db := &DB{sql: d}
	if err := db.migrate(); err != nil {
		return nil, err
	}
	return db, nil
}

func (db *DB) migrate() error {
	_, err := db.sql.Exec(`
CREATE TABLE IF NOT EXISTS config (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS invites (
  token      TEXT PRIMARY KEY,
  label      TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  claimed_at INTEGER,
  revoked    INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS messages (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  created_at INTEGER NOT NULL,
  blob       TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS push_subscriptions (
  endpoint   TEXT PRIMARY KEY,
  token      TEXT NOT NULL,
  p256dh     TEXT NOT NULL,
  auth       TEXT NOT NULL,
  created_at INTEGER NOT NULL
);`)
	return err
}

// ---- config -------------------------------------------------------------

func (db *DB) getConfig(key string) (string, bool, error) {
	var v string
	err := db.sql.QueryRow("SELECT value FROM config WHERE key = ?", key).Scan(&v)
	if err == sql.ErrNoRows {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return v, true, nil
}

func (db *DB) setConfig(key, value string) error {
	_, err := db.sql.Exec(
		"INSERT INTO config(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
		key, value,
	)
	return err
}

// ---- admin token --------------------------------------------------------
//
// The admin token only authorises invite management. It is NOT an encryption
// key — even with it, an attacker cannot read messages. We store only its hash.

func hashToken(t string) string {
	h := sha256.Sum256([]byte(t))
	return hex.EncodeToString(h[:])
}

func randToken() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

// ensureAdminToken sets up the admin token. If env is non-empty it is used.
// Otherwise, if none exists yet, a fresh one is generated. Returns the
// plaintext token only when a new one was generated (so it can be printed once).
func (db *DB) ensureAdminToken(env string) (string, error) {
	if env != "" {
		return "", db.setConfig("admin_token_hash", hashToken(env))
	}
	if _, ok, err := db.getConfig("admin_token_hash"); err != nil || ok {
		return "", err
	}
	tok, err := randToken()
	if err != nil {
		return "", err
	}
	return tok, db.setConfig("admin_token_hash", hashToken(tok))
}

func (db *DB) resetAdminToken() (string, error) {
	tok, err := randToken()
	if err != nil {
		return "", err
	}
	return tok, db.setConfig("admin_token_hash", hashToken(tok))
}

func (db *DB) checkAdmin(token string) bool {
	want, ok, err := db.getConfig("admin_token_hash")
	if err != nil || !ok {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(hashToken(token)), []byte(want)) == 1
}

// ---- invites ------------------------------------------------------------

type Invite struct {
	Token     string `json:"token"`
	Label     string `json:"label"`
	CreatedAt int64  `json:"created_at"`
	ClaimedAt *int64 `json:"claimed_at"`
	Revoked   bool   `json:"revoked"`
}

func (db *DB) createInvite(label string) (Invite, error) {
	tok, err := randToken()
	if err != nil {
		return Invite{}, err
	}
	now := time.Now().Unix()
	_, err = db.sql.Exec(
		"INSERT INTO invites(token, label, created_at) VALUES(?, ?, ?)",
		tok, label, now,
	)
	if err != nil {
		return Invite{}, err
	}
	return Invite{Token: tok, Label: label, CreatedAt: now}, nil
}

func (db *DB) listInvites() ([]Invite, error) {
	rows, err := db.sql.Query(
		"SELECT token, label, created_at, claimed_at, revoked FROM invites ORDER BY created_at DESC",
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Invite{}
	for rows.Next() {
		var inv Invite
		var revoked int
		if err := rows.Scan(&inv.Token, &inv.Label, &inv.CreatedAt, &inv.ClaimedAt, &revoked); err != nil {
			return nil, err
		}
		inv.Revoked = revoked != 0
		out = append(out, inv)
	}
	return out, rows.Err()
}

// inviteStatus reports whether a token exists and whether it is revoked.
func (db *DB) inviteStatus(token string) (exists, revoked bool, err error) {
	var r int
	err = db.sql.QueryRow("SELECT revoked FROM invites WHERE token = ?", token).Scan(&r)
	if err == sql.ErrNoRows {
		return false, false, nil
	}
	if err != nil {
		return false, false, err
	}
	return true, r != 0, nil
}

// inviteLabel returns the admin's label for an invite (used to pre-fill the
// screen name). Empty string if the invite doesn't exist or has no label.
func (db *DB) inviteLabel(token string) (string, error) {
	var label string
	err := db.sql.QueryRow("SELECT label FROM invites WHERE token = ?", token).Scan(&label)
	if err == sql.ErrNoRows {
		return "", nil
	}
	return label, err
}

// claimInvite marks the first use of an invite. Reusable afterwards (so a kid
// can reopen the link on another device) unless revoked.
func (db *DB) claimInvite(token string) error {
	_, err := db.sql.Exec(
		"UPDATE invites SET claimed_at = COALESCE(claimed_at, ?) WHERE token = ? AND revoked = 0",
		time.Now().Unix(), token,
	)
	return err
}

func (db *DB) revokeInvite(token string) error {
	_, err := db.sql.Exec("UPDATE invites SET revoked = 1 WHERE token = ?", token)
	return err
}

// ---- messages -----------------------------------------------------------

type Message struct {
	ID        int64  `json:"id"`
	CreatedAt int64  `json:"created_at"`
	Blob      string `json:"blob"`
}

func (db *DB) insertMessage(blob string) (Message, error) {
	now := time.Now().Unix()
	res, err := db.sql.Exec("INSERT INTO messages(created_at, blob) VALUES(?, ?)", now, blob)
	if err != nil {
		return Message{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return Message{}, err
	}
	return Message{ID: id, CreatedAt: now, Blob: blob}, nil
}

// messagesAfter returns messages with id > after (ascending). When after is 0,
// it returns the most recent `limit` messages instead of the entire history.
func (db *DB) messagesAfter(after int64, limit int) ([]Message, error) {
	var rows *sql.Rows
	var err error
	if after == 0 {
		rows, err = db.sql.Query(
			"SELECT id, created_at, blob FROM (SELECT id, created_at, blob FROM messages ORDER BY id DESC LIMIT ?) ORDER BY id ASC",
			limit,
		)
	} else {
		rows, err = db.sql.Query(
			"SELECT id, created_at, blob FROM messages WHERE id > ? ORDER BY id ASC LIMIT ?",
			after, limit,
		)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Message{}
	for rows.Next() {
		var m Message
		if err := rows.Scan(&m.ID, &m.CreatedAt, &m.Blob); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}
