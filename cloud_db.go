package main

import (
	"database/sql"
	"time"
)

// cloudDB is the provisioner's state: which callers (home servers) may
// provision, and which spaces each caller's users already have (the quota
// ledger). It never holds message data, keys, or anything about a space beyond
// its hostname — the requester ids are the home server's opaque random user
// ids, meaningless outside it.
type cloudDB struct{ sql *sql.DB }

func openCloudDB(path string) (*cloudDB, error) {
	d, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	// One writer at a time keeps WAL happy (mirrors openDB).
	d.SetMaxOpenConns(1)
	for _, p := range []string{
		"PRAGMA journal_mode=WAL",
		"PRAGMA busy_timeout=5000",
		"PRAGMA synchronous=NORMAL",
	} {
		if _, err := d.Exec(p); err != nil {
			return nil, err
		}
	}
	db := &cloudDB{sql: d}
	if err := db.migrate(); err != nil {
		return nil, err
	}
	return db, nil
}

// migrate is additive (CREATE TABLE IF NOT EXISTS), like every other schema in
// this repo, so deploying new code over an existing DB is safe.
func (db *cloudDB) migrate() error {
	_, err := db.sql.Exec(`
-- Who may provision: bearer tokens minted for home servers (cf. the push
-- relay's relay_tokens). Stored hashed — a stolen DB yields no live credential.
CREATE TABLE IF NOT EXISTS caller_tokens (
  id           TEXT PRIMARY KEY,
  label        TEXT NOT NULL,
  token_hash   TEXT NOT NULL UNIQUE,
  created_at   INTEGER NOT NULL,
  last_used_at INTEGER
);
-- Provisioned spaces: the quota ledger. requester is the caller's opaque user
-- id (a home server's random uid) — never an email or name.
CREATE TABLE IF NOT EXISTS spaces (
  host       TEXT PRIMARY KEY,
  caller_id  TEXT NOT NULL,
  requester  TEXT NOT NULL,
  created_at INTEGER NOT NULL
);`)
	return err
}

// mintCallerToken creates a caller token, stores only its hash, and returns the
// plaintext (shown once).
func (db *cloudDB) mintCallerToken(label string) (id, token string, err error) {
	if token, err = randToken(); err != nil {
		return "", "", err
	}
	if id, err = randToken(); err != nil {
		return "", "", err
	}
	_, err = db.sql.Exec(
		`INSERT INTO caller_tokens(id, label, token_hash, created_at) VALUES(?, ?, ?, ?)`,
		id, label, hashToken(token), time.Now().Unix(),
	)
	return id, token, err
}

// authCaller resolves a bearer token to its caller id, bumping last_used_at.
func (db *cloudDB) authCaller(token string) (id string, ok bool) {
	if token == "" {
		return "", false
	}
	if db.sql.QueryRow(
		`SELECT id FROM caller_tokens WHERE token_hash = ?`, hashToken(token),
	).Scan(&id) != nil {
		return "", false
	}
	// Best-effort; a failed bump doesn't deny an otherwise-valid token.
	_, _ = db.sql.Exec(`UPDATE caller_tokens SET last_used_at = ? WHERE id = ?`, time.Now().Unix(), id)
	return id, true
}

// CallerToken is a token row for the admin listing — never the token itself.
type CallerToken struct {
	ID         string `json:"id"`
	Label      string `json:"label"`
	CreatedAt  int64  `json:"created_at"`
	LastUsedAt *int64 `json:"last_used_at"`
}

func (db *cloudDB) listCallerTokens() ([]CallerToken, error) {
	rows, err := db.sql.Query(`SELECT id, label, created_at, last_used_at FROM caller_tokens ORDER BY created_at`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []CallerToken{}
	for rows.Next() {
		var t CallerToken
		if err := rows.Scan(&t.ID, &t.Label, &t.CreatedAt, &t.LastUsedAt); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

func (db *cloudDB) revokeCallerToken(id string) (bool, error) {
	res, err := db.sql.Exec(`DELETE FROM caller_tokens WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// spaceCount is the quota check: how many spaces this caller's requester
// already provisioned.
func (db *cloudDB) spaceCount(callerID, requester string) (int, error) {
	var n int
	err := db.sql.QueryRow(
		`SELECT COUNT(*) FROM spaces WHERE caller_id = ? AND requester = ?`, callerID, requester,
	).Scan(&n)
	return n, err
}

func (db *cloudDB) insertSpace(host, callerID, requester string) error {
	_, err := db.sql.Exec(
		`INSERT INTO spaces(host, caller_id, requester, created_at) VALUES(?, ?, ?, ?)`,
		host, callerID, requester, time.Now().Unix(),
	)
	return err
}

// Space is one provisioned instance in a requester's listing.
type Space struct {
	Host      string `json:"host"`
	URL       string `json:"url"`
	CreatedAt int64  `json:"created_at"`
}

func (db *cloudDB) listSpaces(callerID, requester string) ([]Space, error) {
	rows, err := db.sql.Query(
		`SELECT host, created_at FROM spaces WHERE caller_id = ? AND requester = ? ORDER BY created_at`,
		callerID, requester,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Space{}
	for rows.Next() {
		var s Space
		if err := rows.Scan(&s.Host, &s.CreatedAt); err != nil {
			return nil, err
		}
		s.URL = "https://" + s.Host
		out = append(out, s)
	}
	return out, rows.Err()
}
