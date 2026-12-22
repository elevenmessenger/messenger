package main

import (
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strconv"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	_ "modernc.org/sqlite"
)

// sqliteStore is vaultStore implementation #1 — the zero-config default. The
// home server is content-blind: the one blob per user is opaque,
// client-encrypted bytes; credentials are WebAuthn public keys (useless
// without the authenticator); tokens are stored hashed. There is deliberately
// no email, username, or display name anywhere.
//
// Versions are integer rowversions internally but rendered as opaque strings
// at the vaultStore boundary — the interface (and the wire) never learns
// they're integers.
type sqliteStore struct{ sql *sql.DB }

var _ vaultStore = (*sqliteStore)(nil)

func openSQLiteStore(path string) (*sqliteStore, error) {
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
	db := &sqliteStore{sql: d}
	if err := db.migrate(); err != nil {
		return nil, err
	}
	return db, nil
}

func (db *sqliteStore) migrate() error {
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
-- RETIRED: ceremony proofs became stateless HMAC tokens (stateless.go) —
-- nothing reads or writes this table any more. It stays declared because
-- migrations are additive-only; any leftover rows are expired and inert.
CREATE TABLE IF NOT EXISTS ceremony_proofs (
  proof_hash TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
-- Sign in with Apple anchors (siwa.go): the HMAC(pepper, sub) hash is the
-- only trace of the Apple identity — nothing mailable, nothing reversible.
CREATE TABLE IF NOT EXISTS siwa_anchors (
  sub_hash   TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
-- Email anchors (email.go): only the blind index — HMAC(pepper, address) —
-- is ever stored; no plaintext address exists anywhere at rest.
CREATE TABLE IF NOT EXISTS email_anchors (
  email_hash TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
-- OIDC provider anchors (oidc.go): siwa_anchors generalized — one row per
-- (provider, HMAC(provider pepper, sub)). Apple deliberately STAYS in
-- siwa_anchors (deployed wire compat); these rows are the newer doors
-- (google, microsoft).
CREATE TABLE IF NOT EXISTS oidc_anchors (
  provider   TEXT NOT NULL,
  sub_hash   TEXT NOT NULL,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (provider, sub_hash)
);
-- 🤖 Device sessions (devicesessions.go): a link token's opaque device tag —
-- SHA-256 of a key only a holder of the account's DEK can derive for one
-- device — so removing a device in "Your devices" signs that device out.
-- Keyed by token hash alone (no user_id), so an account merge, which moves
-- link_tokens rows, carries the tags along for free.
CREATE TABLE IF NOT EXISTS link_token_tags (
  token_hash TEXT PRIMARY KEY,
  tag        TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS link_token_tags_by_tag ON link_token_tags(tag);
-- Revoked link tokens (hash + when), kept revokedTokenKeep so the removed
-- device hears "removed" rather than a plain 401 on its next call.
CREATE TABLE IF NOT EXISTS revoked_link_tokens (
  token_hash TEXT PRIMARY KEY,
  revoked_at INTEGER NOT NULL
);
-- 🤖 Approval-push registrations (approvalpush.go): one push address per
-- link token — an APNs device token or a Web Push endpoint + its public
-- encryption parameters. Keyed by token hash (an account merge carries them
-- with the link_tokens rows); listed through link_tokens, so a deleted or
-- revoked token's registration is never used, and is deleted alongside.
-- 🤖 Phrase sign-in (phrase.go): one row per account that has a phrase. The
-- lookup id is HKDF of the PBKDF2-600k-stretched phrase and the pubkey an
-- Ed25519 public key — together a slow guess-checker for whoever steals this
-- table, never a way to sign in or decrypt (docs/accounts-and-recovery.md §
-- Phrase sign-in). user_id is UNIQUE: at most one phrase per account.
CREATE TABLE IF NOT EXISTS phrase_logins (
  lookup_id  TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL UNIQUE,
  version    TEXT NOT NULL,
  pubkey     TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
-- 🤖 Space invites (spaceinvite.go): which account used each invite. The
-- invite itself is a signed token and never stored; only its nonce, once
-- redeemed, so it can't make a second space for someone else.
CREATE TABLE IF NOT EXISTS space_invite_redemptions (
  nonce      TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS push_registrations (
  token_hash   TEXT PRIMARY KEY,
  kind         TEXT NOT NULL,
  device_token TEXT NOT NULL DEFAULT '',
  sandbox      INTEGER NOT NULL DEFAULT 0,
  endpoint     TEXT NOT NULL DEFAULT '',
  p256dh       TEXT NOT NULL DEFAULT '',
  auth         TEXT NOT NULL DEFAULT '',
  updated_at   INTEGER NOT NULL
);` + heldBlobsSchema)
	return err
}

func (s *sqliteStore) redeemSpaceInvite(nonce, uid string) (string, error) {
	if _, err := s.sql.Exec(`INSERT OR IGNORE INTO space_invite_redemptions (nonce, user_id, created_at) VALUES (?, ?, ?)`,
		nonce, uid, time.Now().Unix()); err != nil {
		return "", err
	}
	var owner string
	err := s.sql.QueryRow(`SELECT user_id FROM space_invite_redemptions WHERE nonce = ?`, nonce).Scan(&owner)
	return owner, err
}

func (s *sqliteStore) siwaUser(subHash string) (string, bool) {
	var uid string
	err := s.sql.QueryRow(`SELECT user_id FROM siwa_anchors WHERE sub_hash = ?`, subHash).Scan(&uid)
	if err != nil {
		return "", false
	}
	return uid, true
}

func (s *sqliteStore) insertSiwaAnchor(uid, subHash string) (bool, error) {
	// ON CONFLICT DO NOTHING + re-read: the insert either won the row or
	// someone holds it — same-user is idempotent, different-user is the
	// conflict the handler turns into a 409.
	if _, err := s.sql.Exec(
		`INSERT INTO siwa_anchors (sub_hash, user_id, created_at) VALUES (?, ?, ?)
		 ON CONFLICT (sub_hash) DO NOTHING`,
		subHash, uid, time.Now().Unix()); err != nil {
		return false, err
	}
	owner, ok := s.siwaUser(subHash)
	if !ok {
		return false, errors.New("siwa anchor vanished")
	}
	return owner != uid, nil
}

func (s *sqliteStore) listSiwaAnchors(userID string) ([]Anchor, error) {
	return s.listAnchorRows("SELECT sub_hash, created_at FROM siwa_anchors WHERE user_id = ? ORDER BY created_at", userID)
}

func (s *sqliteStore) deleteSiwaAnchor(userID, subHash string) (deleted, last bool, err error) {
	return s.deleteAnchorRow("siwa_anchors", "sub_hash", userID, subHash)
}

func (s *sqliteStore) emailUser(index string) (string, bool) {
	var uid string
	err := s.sql.QueryRow(`SELECT user_id FROM email_anchors WHERE email_hash = ?`, index).Scan(&uid)
	if err != nil {
		return "", false
	}
	return uid, true
}

func (s *sqliteStore) insertEmailAnchor(uid, index string) (bool, error) {
	// Same shape as insertSiwaAnchor: win the row or read who holds it.
	if _, err := s.sql.Exec(
		`INSERT INTO email_anchors (email_hash, user_id, created_at) VALUES (?, ?, ?)
		 ON CONFLICT (email_hash) DO NOTHING`,
		index, uid, time.Now().Unix()); err != nil {
		return false, err
	}
	owner, ok := s.emailUser(index)
	if !ok {
		return false, errors.New("email anchor vanished")
	}
	return owner != uid, nil
}

func (s *sqliteStore) listEmailAnchors(userID string) ([]Anchor, error) {
	return s.listAnchorRows("SELECT email_hash, created_at FROM email_anchors WHERE user_id = ? ORDER BY created_at", userID)
}

func (s *sqliteStore) deleteEmailAnchor(userID, index string) (deleted, last bool, err error) {
	return s.deleteAnchorRow("email_anchors", "email_hash", userID, index)
}

// The OIDC anchor methods mirror the siwa set with the provider name beside
// the hash — the same row shape, one more key column.

func (s *sqliteStore) oidcUser(provider, subHash string) (string, bool) {
	var uid string
	err := s.sql.QueryRow(`SELECT user_id FROM oidc_anchors WHERE provider = ? AND sub_hash = ?`, provider, subHash).Scan(&uid)
	if err != nil {
		return "", false
	}
	return uid, true
}

func (s *sqliteStore) insertOidcAnchor(uid, provider, subHash string) (bool, error) {
	// Same shape as insertSiwaAnchor: win the row or read who holds it.
	if _, err := s.sql.Exec(
		`INSERT INTO oidc_anchors (provider, sub_hash, user_id, created_at) VALUES (?, ?, ?, ?)
		 ON CONFLICT (provider, sub_hash) DO NOTHING`,
		provider, subHash, uid, time.Now().Unix()); err != nil {
		return false, err
	}
	owner, ok := s.oidcUser(provider, subHash)
	if !ok {
		return false, errors.New("oidc anchor vanished")
	}
	return owner != uid, nil
}

func (s *sqliteStore) listOidcAnchors(userID, provider string) ([]Anchor, error) {
	return s.listAnchorRows("SELECT sub_hash, created_at FROM oidc_anchors WHERE user_id = ? AND provider = ? ORDER BY created_at", userID, provider)
}

// deleteOidcAnchor is deleteAnchorRow with the provider in the predicate —
// the same transaction-atomic last-method guard.
func (s *sqliteStore) deleteOidcAnchor(userID, provider, subHash string) (deleted, last bool, err error) {
	tx, err := s.sql.Begin()
	if err != nil {
		return false, false, err
	}
	defer tx.Rollback()
	var owned int
	e := tx.QueryRow("SELECT 1 FROM oidc_anchors WHERE user_id = ? AND provider = ? AND sub_hash = ?",
		userID, provider, subHash).Scan(&owned)
	if e == sql.ErrNoRows {
		return false, false, nil
	}
	if e != nil {
		return false, false, e
	}
	n, err := signInMethods(tx, userID)
	if err != nil {
		return false, false, err
	}
	if n <= 1 {
		return false, true, nil
	}
	if _, err := tx.Exec("DELETE FROM oidc_anchors WHERE user_id = ? AND provider = ? AND sub_hash = ?",
		userID, provider, subHash); err != nil {
		return false, false, err
	}
	return true, false, tx.Commit()
}

// listAnchorRows runs one of the fixed (id, created_at) listing queries above
// — the anchor listings differ only in table and key column(s).
func (s *sqliteStore) listAnchorRows(query string, args ...any) ([]Anchor, error) {
	rows, err := s.sql.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Anchor{}
	for rows.Next() {
		var a Anchor
		if err := rows.Scan(&a.ID, &a.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

// deleteAnchorRow removes one identity anchor (siwa or email — table and key
// column are in-code constants from the two callers above, never input) under
// the same transaction-atomic last-method guard as deleteCredential.
func (s *sqliteStore) deleteAnchorRow(table, keyCol, userID, hash string) (deleted, last bool, err error) {
	tx, err := s.sql.Begin()
	if err != nil {
		return false, false, err
	}
	defer tx.Rollback()
	var owned int
	e := tx.QueryRow("SELECT 1 FROM "+table+" WHERE user_id = ? AND "+keyCol+" = ?", userID, hash).Scan(&owned)
	if e == sql.ErrNoRows {
		return false, false, nil
	}
	if e != nil {
		return false, false, e
	}
	n, err := signInMethods(tx, userID)
	if err != nil {
		return false, false, err
	}
	if n <= 1 {
		return false, true, nil
	}
	if _, err := tx.Exec("DELETE FROM "+table+" WHERE user_id = ? AND "+keyCol+" = ?", userID, hash); err != nil {
		return false, false, err
	}
	return true, false, tx.Commit()
}

// mergeAccounts (#1098) folds the absorbed account into the survivor in ONE
// transaction: every credential, link token, and anchor row repoints its
// user_id to the survivor, then the absorbed user row goes. Repointing can't
// collide — each table's key column (cred_id, token_hash, the anchor hashes)
// is unique across ALL accounts, and the absorbed account by definition holds
// keys the survivor doesn't. The blob check inside the transaction is the
// store-side belt for the handler's precondition: the client empties the
// absorbed vault first, so merge itself destroys nothing but the empty shell.
func (db *sqliteStore) mergeAccounts(survivor, absorbed string) (mergeMoved, error) {
	var moved mergeMoved
	if survivor == absorbed {
		// Belt: the handler 400s this, but a same-account "merge" reaching the
		// store would delete the account's own user row below.
		return moved, errors.New("merge: survivor and absorbed are the same account")
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return moved, err
	}
	defer tx.Rollback()
	var blobs int
	if err := tx.QueryRow("SELECT COUNT(*) FROM blobs WHERE user_id = ?", absorbed).Scan(&blobs); err != nil {
		return moved, err
	}
	if blobs > 0 {
		return moved, errAbsorbedHasBlob
	}
	// created_at rides along untouched everywhere — a merged anchor keeps its
	// original enrolment time.
	move := func(table string) (int, error) {
		res, err := tx.Exec("UPDATE "+table+" SET user_id = ? WHERE user_id = ?", survivor, absorbed)
		if err != nil {
			return 0, err
		}
		n, err := res.RowsAffected()
		return int(n), err
	}
	for _, table := range []string{"siwa_anchors", "email_anchors", "oidc_anchors"} {
		n, err := move(table)
		if err != nil {
			return mergeMoved{}, err
		}
		moved.Anchors += n
	}
	if moved.Passkeys, err = move("credentials"); err != nil {
		return mergeMoved{}, err
	}
	if moved.Devices, err = move("link_tokens"); err != nil {
		return mergeMoved{}, err
	}
	if _, err := move("held_blobs"); err != nil { // 🤖 set aside by Start fresh
		return mergeMoved{}, err
	}
	// 🤖 The absorbed phrase is retired, not moved (vaultStore.mergeAccounts).
	if _, err := tx.Exec("DELETE FROM phrase_logins WHERE user_id = ?", absorbed); err != nil {
		return mergeMoved{}, err
	}
	if _, err := tx.Exec("DELETE FROM users WHERE id = ?", absorbed); err != nil {
		return mergeMoved{}, err
	}
	return moved, tx.Commit()
}

// signInMethods counts every way into the account — passkeys plus SiwA,
// email, and OIDC-provider anchors, and 🤖 the phrase — inside the caller's transaction, so the
// last-method guard is atomic with the delete it protects.
func signInMethods(tx *sql.Tx, userID string) (int, error) {
	var n int
	err := tx.QueryRow(`SELECT
		  (SELECT COUNT(*) FROM credentials    WHERE user_id = ?)
		+ (SELECT COUNT(*) FROM siwa_anchors   WHERE user_id = ?)
		+ (SELECT COUNT(*) FROM email_anchors  WHERE user_id = ?)
		+ (SELECT COUNT(*) FROM oidc_anchors   WHERE user_id = ?)
		+ (SELECT COUNT(*) FROM phrase_logins  WHERE user_id = ?)`,
		userID, userID, userID, userID, userID).Scan(&n)
	return n, err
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

func (db *sqliteStore) createUser(id string) error {
	_, err := db.sql.Exec("INSERT INTO users(id, created_at) VALUES(?, ?)", id, time.Now().Unix())
	return err
}

func (db *sqliteStore) userExists(id string) bool {
	var x int
	return db.sql.QueryRow("SELECT 1 FROM users WHERE id = ?", id).Scan(&x) == nil
}

// insertCredential stores a verified WebAuthn credential as the library's own
// JSON — public key, sign count, and flags travel together, so upgrades that
// add fields stay additive.
func (db *sqliteStore) insertCredential(userID string, cred *webauthn.Credential) error {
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
func (db *sqliteStore) updateCredential(cred *webauthn.Credential) error {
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

func (db *sqliteStore) credentialsFor(userID string) ([]webauthn.Credential, error) {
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

// credentialUser resolves a credential id to its user — the creds/<credId>
// pointer read. In SQLite the pointer and the credential are one row, so
// resolution and the "still listed" check coincide.
func (db *sqliteStore) credentialUser(credID string) (string, bool) {
	var uid string
	err := db.sql.QueryRow("SELECT user_id FROM credentials WHERE cred_id = ?", credID).Scan(&uid)
	return uid, err == nil
}

// deleteCredential removes one of a user's passkeys (a rogue or lost one).
// It refuses to remove the account's LAST sign-in method — passkeys plus
// siwa/email anchors (#1089 evolved the guard from last-passkey to
// last-method): an account keeping an anchor may shed its final passkey, but
// no removal may leave zero ways in while the blob stays live on the server —
// the explicit path for "I'm done" is the ceremony-gated blob delete.
// deleted=false with last=false means the id is unknown (or someone else's).
func (db *sqliteStore) deleteCredential(userID, credID string) (deleted, last bool, err error) {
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
	n, err := signInMethods(tx, userID)
	if err != nil {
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

// listCredentialMeta returns passkey listing metadata (base64url id +
// enrolment time), enrolment order — the anchors list needs no public keys.
func (db *sqliteStore) listCredentialMeta(userID string) ([]Anchor, error) {
	return db.listAnchorRows("SELECT cred_id, created_at FROM credentials WHERE user_id = ? ORDER BY created_at", userID)
}

// ---- the blob ---------------------------------------------------------------

// getBlob returns the latest version of a user's blob.
func (db *sqliteStore) getBlob(userID string) (data []byte, version string, found bool, err error) {
	var v int64
	err = db.sql.QueryRow(
		"SELECT data, version FROM blobs WHERE user_id = ? ORDER BY version DESC LIMIT 1", userID,
	).Scan(&data, &v)
	if err == sql.ErrNoRows {
		return nil, "", false, nil
	}
	if err != nil {
		return nil, "", false, err
	}
	return data, strconv.FormatInt(v, 10), true, nil
}

// putBlob writes the next version if ifMatch equals the current one ("0" = no
// blob yet). On mismatch it reports conflict=true with the current version so
// the caller can 409 + ETag; the client merges and retries. Old versions past
// blobKeepVersions are pruned. A version string that was never one of ours
// (non-numeric, negative) is errBadVersion, not a conflict.
func (db *sqliteStore) putBlob(userID string, data []byte, ifMatch string) (version string, conflict bool, err error) {
	want, err := strconv.ParseInt(ifMatch, 10, 64)
	if err != nil || want < 0 {
		return "", false, errBadVersion
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return "", false, err
	}
	defer tx.Rollback()
	version, conflict, err = putBlobTx(tx, userID, data, want)
	if err != nil || conflict {
		return version, conflict, err
	}
	return version, false, tx.Commit()
}

// putBlobTx is putBlob's body inside the caller's transaction — shared with
// 🤖 the phrase writes, whose row change must land atomically with the blob.
func putBlobTx(tx *sql.Tx, userID string, data []byte, want int64) (version string, conflict bool, err error) {
	var cur int64
	if err := tx.QueryRow("SELECT COALESCE(MAX(version), 0) FROM blobs WHERE user_id = ?", userID).Scan(&cur); err != nil {
		return "", false, err
	}
	if cur != want {
		return strconv.FormatInt(cur, 10), true, nil
	}
	next := cur + 1
	if _, err := tx.Exec(
		"INSERT INTO blobs(user_id, version, data, updated_at) VALUES(?, ?, ?, ?)",
		userID, next, data, time.Now().Unix(),
	); err != nil {
		return "", false, err
	}
	if _, err := tx.Exec(
		"DELETE FROM blobs WHERE user_id = ? AND version <= ?", userID, next-blobKeepVersions,
	); err != nil {
		return "", false, err
	}
	return strconv.FormatInt(next, 10), false, nil
}

// ---- 🤖 phrase sign-in (phrase.go) -----------------------------------------------

func (db *sqliteStore) phraseUser(lookupID string) (string, phraseRecord, bool, error) {
	var uid string
	rec := phraseRecord{LookupID: lookupID}
	err := db.sql.QueryRow(`SELECT user_id, pubkey, version, created_at FROM phrase_logins WHERE lookup_id = ?`,
		lookupID).Scan(&uid, &rec.Pubkey, &rec.Version, &rec.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return "", phraseRecord{}, false, nil
	}
	if err != nil {
		return "", phraseRecord{}, false, err
	}
	return uid, rec, true, nil
}

func (db *sqliteStore) phraseFor(uid string) (phraseRecord, bool, error) {
	var rec phraseRecord
	err := db.sql.QueryRow(`SELECT lookup_id, pubkey, version, created_at FROM phrase_logins WHERE user_id = ?`,
		uid).Scan(&rec.LookupID, &rec.Pubkey, &rec.Version, &rec.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return phraseRecord{}, false, nil
	}
	if err != nil {
		return phraseRecord{}, false, err
	}
	return rec, true, nil
}

// setPhrase is one transaction: the lookup-id ownership check, the blob CAS,
// then the row swap (any earlier phrase retired). Any refusal rolls the lot
// back, so the row and the wrap can never disagree.
func (db *sqliteStore) setPhrase(uid string, rec phraseRecord, blob []byte, ifMatch string) (string, error) {
	want, err := strconv.ParseInt(ifMatch, 10, 64)
	if err != nil || want < 0 {
		return "", errBadVersion
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	version, err := setPhraseTx(tx, uid, rec, blob, want)
	if err != nil {
		return version, err
	}
	return version, tx.Commit()
}

// setPhraseTx is setPhrase's body inside the caller's transaction, shared with
// startFresh.
func setPhraseTx(tx *sql.Tx, uid string, rec phraseRecord, blob []byte, want int64) (string, error) {
	var owner string
	switch err := tx.QueryRow(`SELECT user_id FROM phrase_logins WHERE lookup_id = ?`, rec.LookupID).Scan(&owner); {
	case err == nil && owner != uid:
		return "", errPhraseTaken
	case err != nil && !errors.Is(err, sql.ErrNoRows):
		return "", err
	}
	version, conflict, err := putBlobTx(tx, uid, blob, want)
	if err != nil {
		return "", err
	}
	if conflict {
		return version, errPhraseVaultConflict
	}
	if _, err := tx.Exec(`DELETE FROM phrase_logins WHERE user_id = ?`, uid); err != nil {
		return "", err
	}
	if _, err := tx.Exec(`INSERT INTO phrase_logins (lookup_id, user_id, version, pubkey, created_at) VALUES (?, ?, ?, ?, ?)`,
		rec.LookupID, uid, rec.Version, rec.Pubkey, rec.CreatedAt); err != nil {
		return "", err
	}
	return version, nil
}

// removePhrase: the last-method guard and the blob CAS in the same
// transaction as the delete they protect.
func (db *sqliteStore) removePhrase(uid string, blob []byte, ifMatch string) (string, error) {
	want, err := strconv.ParseInt(ifMatch, 10, 64)
	if err != nil || want < 0 {
		return "", errBadVersion
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	var has int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM phrase_logins WHERE user_id = ?`, uid).Scan(&has); err != nil {
		return "", err
	}
	if has == 0 {
		return "", errNoPhrase
	}
	n, err := signInMethods(tx, uid)
	if err != nil {
		return "", err
	}
	if n <= 1 {
		return "", errLastMethod
	}
	version, conflict, err := putBlobTx(tx, uid, blob, want)
	if err != nil {
		return "", err
	}
	if conflict {
		return version, errPhraseVaultConflict
	}
	if _, err := tx.Exec(`DELETE FROM phrase_logins WHERE user_id = ?`, uid); err != nil {
		return "", err
	}
	return version, tx.Commit()
}

// listBlobVersions returns the retained versions, newest first.
func (db *sqliteStore) listBlobVersions(userID string) ([]string, error) {
	rows, err := db.sql.Query("SELECT version FROM blobs WHERE user_id = ? ORDER BY version DESC", userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var v int64
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		out = append(out, strconv.FormatInt(v, 10))
	}
	return out, rows.Err()
}

// deleteBlob removes every version — history included, that's the point of the
// ceremony gate in front of it.
func (db *sqliteStore) deleteBlob(userID string) error {
	_, err := db.sql.Exec("DELETE FROM blobs WHERE user_id = ?", userID)
	return err
}

// ---- device link tokens -----------------------------------------------------

// createLinkToken mints a bearer token for a user and returns the plaintext
// (shown/stored client-side once; only the hash persists here).
func (db *sqliteStore) createLinkToken(userID string) (string, error) {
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

// linkTokenUser resolves a token hash to its user and bumps last_seen — but
// only when the recorded value is over a day stale. last_seen exists solely
// for the devices list, where day granularity is plenty, and on a CAS'd
// object store a write-per-read would turn every authenticated GET into a
// PUT (#550 Phase 0).
func (db *sqliteStore) linkTokenUser(tokenHash string) (string, bool) {
	var uid string
	if db.sql.QueryRow("SELECT user_id FROM link_tokens WHERE token_hash = ?", tokenHash).Scan(&uid) != nil {
		return "", false
	}
	now := time.Now().Unix()
	db.sql.Exec("UPDATE link_tokens SET last_seen = ? WHERE token_hash = ? AND last_seen < ?",
		now, tokenHash, now-lastSeenGranularity)
	return uid, true
}

func (db *sqliteStore) listDevices(userID string) ([]Device, error) {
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

// linkTokenID returns the device id behind a token hash, so the devices list
// can mark "this device".
func (db *sqliteStore) linkTokenID(tokenHash string) string {
	var id string
	db.sql.QueryRow("SELECT id FROM link_tokens WHERE token_hash = ?", tokenHash).Scan(&id)
	return id
}

// deleteDevice revokes one of the user's link tokens. ok=false when the id
// doesn't exist or belongs to someone else.
func (db *sqliteStore) deleteDevice(userID, id string) (bool, error) {
	// 🤖 Its device tag goes with it (best effort — an orphaned tag row
	// names no live token and is never consulted without one).
	db.sql.Exec("DELETE FROM link_token_tags WHERE token_hash IN (SELECT token_hash FROM link_tokens WHERE user_id = ? AND id = ?)", userID, id)
	db.sql.Exec("DELETE FROM push_registrations WHERE token_hash IN (SELECT token_hash FROM link_tokens WHERE user_id = ? AND id = ?)", userID, id)
	res, err := db.sql.Exec("DELETE FROM link_tokens WHERE user_id = ? AND id = ?", userID, id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// ---- 🤖 device sessions (devicesessions.go) -----------------------------------

func (db *sqliteStore) bindLinkTokenTag(userID, tokenHash, tag string) error {
	_, err := db.sql.Exec(`INSERT INTO link_token_tags(token_hash, tag)
		SELECT token_hash, ? FROM link_tokens WHERE token_hash = ? AND user_id = ?
		ON CONFLICT(token_hash) DO UPDATE SET tag = excluded.tag`, tag, tokenHash, userID)
	return err
}

// revokeTaggedTokens deletes the tagged tokens and records them revoked in
// one transaction, then prunes revoked rows past the retention window.
func (db *sqliteStore) revokeTaggedTokens(userID, tag string, now time.Time) ([]string, error) {
	tx, err := db.sql.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	rows, err := tx.Query(`SELECT l.token_hash FROM link_tokens l
		JOIN link_token_tags t ON t.token_hash = l.token_hash
		WHERE l.user_id = ? AND t.tag = ?`, userID, tag)
	if err != nil {
		return nil, err
	}
	var hashes []string
	for rows.Next() {
		var h string
		if err := rows.Scan(&h); err != nil {
			rows.Close()
			return nil, err
		}
		hashes = append(hashes, h)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, h := range hashes {
		if _, err := tx.Exec("DELETE FROM link_tokens WHERE token_hash = ?", h); err != nil {
			return nil, err
		}
		if _, err := tx.Exec("DELETE FROM link_token_tags WHERE token_hash = ?", h); err != nil {
			return nil, err
		}
		if _, err := tx.Exec("DELETE FROM push_registrations WHERE token_hash = ?", h); err != nil {
			return nil, err
		}
		if _, err := tx.Exec(`INSERT INTO revoked_link_tokens(token_hash, revoked_at) VALUES(?, ?)
			ON CONFLICT(token_hash) DO UPDATE SET revoked_at = excluded.revoked_at`, h, now.Unix()); err != nil {
			return nil, err
		}
	}
	if _, err := tx.Exec("DELETE FROM revoked_link_tokens WHERE revoked_at < ?",
		now.Add(-revokedTokenKeep).Unix()); err != nil {
		return nil, err
	}
	return hashes, tx.Commit()
}

func (db *sqliteStore) linkTokenRevoked(tokenHash string) bool {
	var at int64
	if db.sql.QueryRow("SELECT revoked_at FROM revoked_link_tokens WHERE token_hash = ?", tokenHash).Scan(&at) != nil {
		return false
	}
	return time.Unix(at, 0).After(time.Now().Add(-revokedTokenKeep))
}

// ---- 🤖 approval-push registrations (approvalpush.go) ----------------------------

func (db *sqliteStore) putPushReg(userID, tokenHash string, reg pushReg) error {
	sandbox := 0
	if reg.Sandbox {
		sandbox = 1
	}
	var owned int
	if db.sql.QueryRow("SELECT COUNT(*) FROM link_tokens WHERE token_hash = ? AND user_id = ?", tokenHash, userID).Scan(&owned) != nil || owned == 0 {
		return nil // not uid's token: a silent no-op
	}
	if _, err := db.sql.Exec(`DELETE FROM push_registrations
		WHERE token_hash != ? AND token_hash IN (SELECT token_hash FROM link_tokens WHERE user_id = ?)
		AND ((kind = 'apns' AND ? != '' AND device_token = ?) OR (kind = 'web' AND ? != '' AND endpoint = ?))`,
		tokenHash, userID, reg.DeviceToken, reg.DeviceToken, reg.Endpoint, reg.Endpoint); err != nil {
		return err
	}
	_, err := db.sql.Exec(`INSERT INTO push_registrations(token_hash, kind, device_token, sandbox, endpoint, p256dh, auth, updated_at)
		SELECT token_hash, ?, ?, ?, ?, ?, ?, ? FROM link_tokens WHERE token_hash = ? AND user_id = ?
		ON CONFLICT(token_hash) DO UPDATE SET kind = excluded.kind, device_token = excluded.device_token,
		  sandbox = excluded.sandbox, endpoint = excluded.endpoint, p256dh = excluded.p256dh,
		  auth = excluded.auth, updated_at = excluded.updated_at`,
		reg.Kind, reg.DeviceToken, sandbox, reg.Endpoint, reg.P256dh, reg.Auth, reg.Updated, tokenHash, userID)
	return err
}

func (db *sqliteStore) deletePushReg(userID, tokenHash string) error {
	_, err := db.sql.Exec(`DELETE FROM push_registrations WHERE token_hash = ?
		AND token_hash IN (SELECT token_hash FROM link_tokens WHERE user_id = ?)`, tokenHash, userID)
	return err
}

func (db *sqliteStore) listPushRegs(userID string) ([]pushReg, error) {
	rows, err := db.sql.Query(`SELECT p.token_hash, p.kind, p.device_token, p.sandbox, p.endpoint, p.p256dh, p.auth, p.updated_at
		FROM push_registrations p JOIN link_tokens l ON l.token_hash = p.token_hash
		WHERE l.user_id = ? ORDER BY p.updated_at`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []pushReg
	for rows.Next() {
		var r pushReg
		var sandbox int
		if err := rows.Scan(&r.TokenHash, &r.Kind, &r.DeviceToken, &sandbox, &r.Endpoint, &r.P256dh, &r.Auth, &r.Updated); err != nil {
			return nil, err
		}
		r.Sandbox = sandbox != 0
		out = append(out, r)
	}
	return out, rows.Err()
}
