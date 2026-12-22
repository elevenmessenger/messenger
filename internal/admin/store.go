package admin

import (
	"crypto/rand"
	"database/sql"
	"encoding/json"
	"errors"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	_ "modernc.org/sqlite"

	"lchat/internal/tokens"
)

// 🤖 store is the admin's own small database: which devices each operator has
// set up, who is signed in, which one-time things are spent, the invitations
// they sent (invites.go), and the last report (source.go).
type store struct{ sql *sql.DB }

func openStore(path string) (*store, error) {
	d, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	d.SetMaxOpenConns(1)
	for _, q := range []string{
		"PRAGMA journal_mode=WAL", "PRAGMA busy_timeout=5000", "PRAGMA synchronous=NORMAL",
		`CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value BLOB NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS passkeys (
			id TEXT PRIMARY KEY, email TEXT NOT NULL, credential TEXT NOT NULL, created_at INTEGER NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS sessions (
			token_hash TEXT PRIMARY KEY, email TEXT NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL)`,
		inviteTable,
		// One-time things already used: an operator link, or a finished sign-in.
		`CREATE TABLE IF NOT EXISTS spent (id TEXT PRIMARY KEY, forget_at INTEGER NOT NULL)`,
	} {
		if _, err := d.Exec(q); err != nil {
			d.Close()
			return nil, err
		}
	}
	return &store{sql: d}, nil
}

// secret is the key the sign-in cookie is sealed with: made on first start.
func (db *store) secret() ([]byte, error) {
	fresh := make([]byte, 32)
	if _, err := rand.Read(fresh); err != nil {
		return nil, err
	}
	if _, err := db.sql.Exec(`INSERT OR IGNORE INTO settings (key, value) VALUES ('seal', ?)`, fresh); err != nil {
		return nil, err
	}
	var key []byte
	err := db.sql.QueryRow(`SELECT value FROM settings WHERE key = 'seal'`).Scan(&key)
	return key, err
}

func (db *store) passkeys(email string) ([]webauthn.Credential, error) {
	rows, err := db.sql.Query(`SELECT credential FROM passkeys WHERE email = ? ORDER BY created_at`, email)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []webauthn.Credential
	for rows.Next() {
		var raw string
		var c webauthn.Credential
		if err := rows.Scan(&raw); err != nil {
			return nil, err
		}
		if err := json.Unmarshal([]byte(raw), &c); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (db *store) isSpent(id string) (bool, error) {
	var n int
	err := db.sql.QueryRow(`SELECT count(*) FROM spent WHERE id = ?`, id).Scan(&n)
	return n > 0, err
}

var errSpent = errors.New("already used")

// spend marks a one-time id used, or answers errSpent. Ids are kept until
// forget, when whatever they came from has expired anyway.
func spend(tx *sql.Tx, id string, forget, now time.Time) error {
	if _, err := tx.Exec(`DELETE FROM spent WHERE forget_at < ?`, now.Unix()); err != nil {
		return err
	}
	res, err := tx.Exec(`INSERT OR IGNORE INTO spent (id, forget_at) VALUES (?, ?)`, id, forget.Unix())
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n == 0 {
		return errors.Join(err, errSpent)
	}
	return nil
}

// addPasskey spends an operator link and stores the device it set up, all or
// nothing. replace drops the operator's other devices and sessions first: how
// a lost device is shut out.
func (db *store) addPasskey(link linkClaims, c *webauthn.Credential, now time.Time) error {
	raw, err := json.Marshal(c)
	if err != nil {
		return err
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := spend(tx, "link:"+link.Nonce, time.Unix(link.Expires, 0), now); err != nil {
		return err
	}
	if link.Replace {
		for _, table := range []string{"passkeys", "sessions"} {
			if _, err := tx.Exec(`DELETE FROM `+table+` WHERE email = ?`, link.Email); err != nil {
				return err
			}
		}
	}
	if _, err := tx.Exec(`INSERT INTO passkeys (id, email, credential, created_at) VALUES (?, ?, ?, ?)`,
		b64(c.ID), link.Email, raw, now.Unix()); err != nil {
		return err
	}
	return tx.Commit()
}

// usePasskey records a finished sign-in: its challenge can't be answered
// twice, and the device's use count is kept (how a copied key shows itself).
func (db *store) usePasskey(challenge string, c *webauthn.Credential, now time.Time) error {
	raw, err := json.Marshal(c)
	if err != nil {
		return err
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := spend(tx, "signin:"+challenge, now.Add(2*ceremonyTTL), now); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE passkeys SET credential = ? WHERE id = ?`, raw, b64(c.ID)); err != nil {
		return err
	}
	return tx.Commit()
}

func (db *store) newSession(email string, now time.Time) (string, error) {
	tok, err := tokens.New()
	if err != nil {
		return "", err
	}
	if _, err := db.sql.Exec(`DELETE FROM sessions WHERE expires_at < ?`, now.Unix()); err != nil {
		return "", err
	}
	_, err = db.sql.Exec(`INSERT INTO sessions (token_hash, email, created_at, expires_at) VALUES (?, ?, ?, ?)`,
		tokens.Hash(tok), email, now.Unix(), now.Add(sessionTTL).Unix())
	return tok, err
}

func (db *store) sessionEmail(tok string, now time.Time) (string, bool) {
	var email string
	err := db.sql.QueryRow(`SELECT email FROM sessions WHERE token_hash = ? AND expires_at > ?`,
		tokens.Hash(tok), now.Unix()).Scan(&email)
	return email, err == nil
}

func (db *store) endSession(tok string) error {
	_, err := db.sql.Exec(`DELETE FROM sessions WHERE token_hash = ?`, tokens.Hash(tok))
	return err
}
