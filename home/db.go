package main

import (
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	_ "modernc.org/sqlite"
)

// blobKeepVersions is how many blob versions the server retains per user —
// overwrite protection against a stolen link token trashing the backup (the
// token can write, but the previous versions survive until pushed out).
const blobKeepVersions = 5

// ceremonyWindow is how long a ceremony proof stays "fresh". Destructive ops
// (revoking devices, deleting the blob) demand a passkey ceremony completed
// within this window, so a stolen link token can never reduce access.
const ceremonyWindow = 5 * time.Minute

// DB wraps the SQLite connection. The home server is content-blind: the one
// blob per user is opaque, client-encrypted bytes; credentials are WebAuthn
// public keys (useless without the authenticator); tokens are stored hashed.
// There is deliberately no email, username, or display name anywhere.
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
CREATE TABLE IF NOT EXISTS users (
  id         TEXT PRIMARY KEY,        -- random; the only identity there is
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS credentials (
  cred_id    TEXT PRIMARY KEY,        -- base64url WebAuthn credential id
  user_id    TEXT NOT NULL,
  credential TEXT NOT NULL,           -- webauthn.Credential JSON (public key, sign count, flags)
  created_at INTEGER NOT NULL
);
-- One logical blob per user, kept as its last few versions (overwrite
-- protection). The latest version is the blob; older rows are history.
CREATE TABLE IF NOT EXISTS blobs (
  user_id    TEXT NOT NULL,
  version    INTEGER NOT NULL,
  data       BLOB NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (user_id, version)
);
-- Device link tokens: bearer credentials minted after a verified ceremony.
-- Only the hash is stored (cf. device_tokens in the messenger) — a stolen DB
-- yields no live credential. id is a separate random handle so the devices
-- list can name a token without revealing anything derived from it.
CREATE TABLE IF NOT EXISTS link_tokens (
  id         TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL UNIQUE,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  last_seen  INTEGER NOT NULL
);
-- Ceremony proofs: short-lived, hashed bearer values minted by login/finish.
-- Presenting one proves a passkey ceremony happened within ceremonyWindow —
-- the gate for destructive ops. Expired rows are pruned opportunistically.
CREATE TABLE IF NOT EXISTS ceremony_proofs (
  proof_hash TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL
);`)
	return err
}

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

// ---- users + credentials --------------------------------------------------

func (db *DB) createUser(id string) error {
	_, err := db.sql.Exec("INSERT INTO users(id, created_at) VALUES(?, ?)", id, time.Now().Unix())
	return err
}

func (db *DB) userExists(id string) bool {
	var x int
	return db.sql.QueryRow("SELECT 1 FROM users WHERE id = ?", id).Scan(&x) == nil
}

// insertCredential stores a verified WebAuthn credential as the library's own
// JSON — public key, sign count, and flags travel together, so upgrades that
// add fields stay additive.
func (db *DB) insertCredential(userID string, cred *webauthn.Credential) error {
	blob, err := json.Marshal(cred)
	if err != nil {
		return err
	}
	_, err = db.sql.Exec(
		"INSERT INTO credentials(cred_id, user_id, credential, created_at) VALUES(?, ?, ?, ?)",
		base64.RawURLEncoding.EncodeToString(cred.ID), userID, string(blob), time.Now().Unix(),
	)
	return err
}

// updateCredential persists post-ceremony state (sign count, backup flags).
func (db *DB) updateCredential(cred *webauthn.Credential) error {
	blob, err := json.Marshal(cred)
	if err != nil {
		return err
	}
	_, err = db.sql.Exec(
		"UPDATE credentials SET credential = ? WHERE cred_id = ?",
		string(blob), base64.RawURLEncoding.EncodeToString(cred.ID),
	)
	return err
}

func (db *DB) credentialsFor(userID string) ([]webauthn.Credential, error) {
	rows, err := db.sql.Query("SELECT credential FROM credentials WHERE user_id = ? ORDER BY created_at", userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []webauthn.Credential{}
	for rows.Next() {
		var blob string
		if err := rows.Scan(&blob); err != nil {
			return nil, err
		}
		var c webauthn.Credential
		if err := json.Unmarshal([]byte(blob), &c); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// deleteCredential removes one of a user's passkeys (a rogue or lost one).
// It refuses to remove the LAST credential: the blob would be orphaned (no
// passkey could ever unwrap its DEK again) while staying live on the server —
// the explicit path for "I'm done" is the ceremony-gated blob delete.
// deleted=false with last=false means the id is unknown (or someone else's).
func (db *DB) deleteCredential(userID, credID string) (deleted, last bool, err error) {
	tx, err := db.sql.Begin()
	if err != nil {
		return false, false, err
	}
	defer tx.Rollback()
	var owned int
	e := tx.QueryRow("SELECT 1 FROM credentials WHERE user_id = ? AND cred_id = ?", userID, credID).Scan(&owned)
	if e == sql.ErrNoRows {
		return false, false, nil
	}
	if e != nil {
		return false, false, e
	}
	var n int
	if err := tx.QueryRow("SELECT COUNT(*) FROM credentials WHERE user_id = ?", userID).Scan(&n); err != nil {
		return false, false, err
	}
	if n <= 1 {
		return false, true, nil
	}
	if _, err := tx.Exec("DELETE FROM credentials WHERE user_id = ? AND cred_id = ?", userID, credID); err != nil {
		return false, false, err
	}
	return true, false, tx.Commit()
}

// ---- the blob ---------------------------------------------------------------

// getBlob returns the latest version of a user's blob.
func (db *DB) getBlob(userID string) (data []byte, version int64, ok bool, err error) {
	err = db.sql.QueryRow(
		"SELECT data, version FROM blobs WHERE user_id = ? ORDER BY version DESC LIMIT 1", userID,
	).Scan(&data, &version)
	if err == sql.ErrNoRows {
		return nil, 0, false, nil
	}
	if err != nil {
		return nil, 0, false, err
	}
	return data, version, true, nil
}

// putBlob writes the next version if ifMatch equals the current one (0 = no
// blob yet). On mismatch it reports conflict=true with the current version so
// the caller can 409 + ETag; the client merges and retries. Old versions past
// blobKeepVersions are pruned.
func (db *DB) putBlob(userID string, data []byte, ifMatch int64) (newVersion int64, conflict bool, err error) {
	tx, err := db.sql.Begin()
	if err != nil {
		return 0, false, err
	}
	defer tx.Rollback()
	var cur int64
	if err := tx.QueryRow("SELECT COALESCE(MAX(version), 0) FROM blobs WHERE user_id = ?", userID).Scan(&cur); err != nil {
		return 0, false, err
	}
	if cur != ifMatch {
		return cur, true, nil
	}
	newVersion = cur + 1
	if _, err := tx.Exec(
		"INSERT INTO blobs(user_id, version, data, updated_at) VALUES(?, ?, ?, ?)",
		userID, newVersion, data, time.Now().Unix(),
	); err != nil {
		return 0, false, err
	}
	if _, err := tx.Exec(
		"DELETE FROM blobs WHERE user_id = ? AND version <= ?", userID, newVersion-blobKeepVersions,
	); err != nil {
		return 0, false, err
	}
	return newVersion, false, tx.Commit()
}

// deleteBlob removes every version — history included, that's the point of the
// ceremony gate in front of it.
func (db *DB) deleteBlob(userID string) error {
	_, err := db.sql.Exec("DELETE FROM blobs WHERE user_id = ?", userID)
	return err
}

// ---- device link tokens -----------------------------------------------------

// createLinkToken mints a bearer token for a user and returns the plaintext
// (shown/stored client-side once; only the hash persists here).
func (db *DB) createLinkToken(userID string) (string, error) {
	tok, err := randToken()
	if err != nil {
		return "", err
	}
	id, err := randToken()
	if err != nil {
		return "", err
	}
	now := time.Now().Unix()
	_, err = db.sql.Exec(
		"INSERT INTO link_tokens(id, token_hash, user_id, created_at, last_seen) VALUES(?, ?, ?, ?, ?)",
		id, hashToken(tok), userID, now, now,
	)
	return tok, err
}

// linkTokenUser resolves a presented token to its user and bumps last_seen.
func (db *DB) linkTokenUser(token string) (string, bool) {
	var uid string
	if db.sql.QueryRow("SELECT user_id FROM link_tokens WHERE token_hash = ?", hashToken(token)).Scan(&uid) != nil {
		return "", false
	}
	db.sql.Exec("UPDATE link_tokens SET last_seen = ? WHERE token_hash = ?", time.Now().Unix(), hashToken(token))
	return uid, true
}

// Device is link-token metadata for the devices list — ids and timestamps
// only, never token values (or anything derived from them).
type Device struct {
	ID        string `json:"id"`
	CreatedAt int64  `json:"created_at"`
	LastSeen  int64  `json:"last_seen"`
	Current   bool   `json:"current,omitempty"`
}

func (db *DB) listDevices(userID string) ([]Device, error) {
	rows, err := db.sql.Query(
		"SELECT id, created_at, last_seen FROM link_tokens WHERE user_id = ? ORDER BY created_at", userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Device{}
	for rows.Next() {
		var d Device
		if err := rows.Scan(&d.ID, &d.CreatedAt, &d.LastSeen); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// linkTokenID returns the device id of a presented token, so the devices list
// can mark "this device".
func (db *DB) linkTokenID(token string) string {
	var id string
	db.sql.QueryRow("SELECT id FROM link_tokens WHERE token_hash = ?", hashToken(token)).Scan(&id)
	return id
}

// deleteDevice revokes one of the user's link tokens. ok=false when the id
// doesn't exist or belongs to someone else.
func (db *DB) deleteDevice(userID, id string) (bool, error) {
	res, err := db.sql.Exec("DELETE FROM link_tokens WHERE user_id = ? AND id = ?", userID, id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// ---- ceremony proofs ----------------------------------------------------------

// createCeremonyProof mints the short-lived proof returned by a verified
// passkey ceremony (login/register finish). Expired rows are swept here so the
// table never needs external housekeeping.
func (db *DB) createCeremonyProof(userID string) (string, error) {
	proof, err := randToken()
	if err != nil {
		return "", err
	}
	now := time.Now().Unix()
	db.sql.Exec("DELETE FROM ceremony_proofs WHERE created_at < ?", now-int64(ceremonyWindow.Seconds()))
	_, err = db.sql.Exec(
		"INSERT INTO ceremony_proofs(proof_hash, user_id, created_at) VALUES(?, ?, ?)",
		hashToken(proof), userID, now,
	)
	return proof, err
}

// ceremonyUser resolves a presented proof, honouring the freshness window.
func (db *DB) ceremonyUser(proof string) (string, bool) {
	var uid string
	err := db.sql.QueryRow(
		"SELECT user_id FROM ceremony_proofs WHERE proof_hash = ? AND created_at >= ?",
		hashToken(proof), time.Now().Unix()-int64(ceremonyWindow.Seconds()),
	).Scan(&uid)
	return uid, err == nil
}
