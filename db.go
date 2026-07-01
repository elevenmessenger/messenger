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
);
CREATE TABLE IF NOT EXISTS reactions (
  message_id INTEGER NOT NULL,
  token      TEXT NOT NULL,
  emoji      TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (message_id, token, emoji)
);
CREATE TABLE IF NOT EXISTS blobs (
  id         TEXT PRIMARY KEY,
  data       BLOB NOT NULL,
  size       INTEGER NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS users (
  id         TEXT PRIMARY KEY,
  label      TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS key_invites (
  id         TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  wrapped    TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER,
  used_at    INTEGER
);
CREATE TABLE IF NOT EXISTS device_tokens (
  token_hash TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  label      TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS link_previews (
  url         TEXT PRIMARY KEY,
  title       TEXT NOT NULL DEFAULT '',
  description TEXT NOT NULL DEFAULT '',
  image       TEXT NOT NULL DEFAULT '',
  ok          INTEGER NOT NULL DEFAULT 0,
  fetched_at  INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS threads (
  id         TEXT PRIMARY KEY,
  kind       TEXT NOT NULL,          -- self | dm | group
  name_blob  TEXT,                   -- client-encrypted group name (null for dm/self)
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS thread_members (
  thread_id  TEXT NOT NULL,
  user_id    TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (thread_id, user_id)
);
CREATE TABLE IF NOT EXISTS thread_keys (
  thread_id TEXT NOT NULL,           -- the thread's AES key, wrapped to each
  user_id   TEXT NOT NULL,           -- member's user public key (server-blind)
  wrapped   TEXT NOT NULL,
  PRIMARY KEY (thread_id, user_id)
);
CREATE TABLE IF NOT EXISTS dm_pairs (
  user_a    TEXT NOT NULL,           -- canonical (user_a < user_b) so there is
  user_b    TEXT NOT NULL,           -- exactly one DM thread per pair
  thread_id TEXT NOT NULL,
  PRIMARY KEY (user_a, user_b)
);
-- one shared instance key, wrapped to each member's pubkey, for all-members
-- content like profile photos. The server stays blind.
CREATE TABLE IF NOT EXISTS instance_keys (
  user_id TEXT PRIMARY KEY,
  wrapped TEXT NOT NULL
);
-- per-user "closed" chats: a thread hidden from that user's list (synced across
-- their devices). Just a marker — no content. Cleared for everyone on new
-- activity (see insertMessage) so a closed chat returns when it's messaged.
CREATE TABLE IF NOT EXISTS hidden_threads (
  user_id   TEXT NOT NULL,
  thread_id TEXT NOT NULL,
  PRIMARY KEY (user_id, thread_id)
);
-- Console-managed config for an agent (bot), keyed by its user id: the model,
-- system prompt (personality), and reference docs the sidecar applies. This is
-- operator config, not message content; the sidecar pulls it with its own token.
CREATE TABLE IF NOT EXISTS bot_configs (
  user_id       TEXT PRIMARY KEY,
  model         TEXT NOT NULL DEFAULT '',
  system_prompt TEXT NOT NULL DEFAULT '',
  docs          TEXT NOT NULL DEFAULT '',
  updated_at    INTEGER NOT NULL
);`)
	if err != nil {
		return err
	}
	// Additive column migrations (older DBs created `messages` without these).
	// author_hash is hashToken(senderToken) — lets the server enforce that only
	// the original author may edit, without ever seeing the (encrypted) author
	// name. edited_at is set when a message is edited in place.
	for _, c := range []string{
		"ALTER TABLE messages ADD COLUMN author_hash TEXT",
		"ALTER TABLE messages ADD COLUMN edited_at INTEGER",
		// Multi-thread (docs/threads-and-dms.md): which thread a message belongs to,
		// and each user's ECDH public key (the roster). Both additive over old DBs.
		"ALTER TABLE messages ADD COLUMN thread_id TEXT",
		"ALTER TABLE users ADD COLUMN public_key TEXT",
		// Profile photo: an encrypted blob id (encrypted with the instance key).
		"ALTER TABLE users ADD COLUMN avatar_blob TEXT",
		// Group photo: an encrypted blob id (encrypted with the thread key).
		"ALTER TABLE threads ADD COLUMN avatar_blob TEXT",
		// Bot flag: a user driven by an agent (see agent/), not a person. Only
		// used to badge them in the UI — it grants no privilege.
		"ALTER TABLE users ADD COLUMN is_agent INTEGER NOT NULL DEFAULT 0",
	} {
		if _, err := db.sql.Exec(c); err != nil && !strings.Contains(err.Error(), "duplicate column") {
			return err
		}
	}
	return nil
}

// ---- link previews (cache) ----------------------------------------------

func (db *DB) getLinkPreview(u string) (LinkPreview, bool, error) {
	var pv LinkPreview
	var ok int
	err := db.sql.QueryRow(
		"SELECT url, title, description, image, ok, fetched_at FROM link_previews WHERE url = ?", u,
	).Scan(&pv.URL, &pv.Title, &pv.Description, &pv.Image, &ok, &pv.FetchedAt)
	if err == sql.ErrNoRows {
		return LinkPreview{}, false, nil
	}
	if err != nil {
		return LinkPreview{}, false, err
	}
	pv.OK = ok != 0
	return pv, true, nil
}

func (db *DB) putLinkPreview(pv LinkPreview) error {
	ok := 0
	if pv.OK {
		ok = 1
	}
	_, err := db.sql.Exec(
		`INSERT INTO link_previews(url, title, description, image, ok, fetched_at)
		 VALUES(?, ?, ?, ?, ?, ?)
		 ON CONFLICT(url) DO UPDATE SET
		   title=excluded.title, description=excluded.description,
		   image=excluded.image, ok=excluded.ok, fetched_at=excluded.fetched_at`,
		pv.URL, pv.Title, pv.Description, pv.Image, ok, pv.FetchedAt,
	)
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

// ---- users, key-invites, device tokens (invite redesign) ----------------
//
// The server stores a client-WRAPPED group key per invite, keyed by an id the
// client derives from a secret it never sends (see docs/invite-redesign.md). The
// server can't unwrap. Claiming an invite mints a device token for ongoing auth.

type User struct {
	ID        string `json:"id"`
	Label     string `json:"label"`
	CreatedAt int64  `json:"created_at"`
	// Devices is how many devices have claimed in (0 = invited but not joined).
	Devices int `json:"devices"`
	// JoinedAt is when they first claimed a device (nil until they join).
	JoinedAt *int64 `json:"joined_at,omitempty"`
	// Pending is true while an unused, unexpired invite link is still out there.
	Pending bool `json:"pending"`
}

func (db *DB) createUser(label string) (string, error) {
	id, err := randToken()
	if err != nil {
		return "", err
	}
	_, err = db.sql.Exec("INSERT INTO users(id, label, created_at) VALUES(?, ?, ?)", id, label, time.Now().Unix())
	return id, err
}

func (db *DB) listUsers() ([]User, error) {
	now := time.Now().Unix()
	rows, err := db.sql.Query(`
		SELECT u.id, u.label, u.created_at,
		  (SELECT COUNT(*) FROM device_tokens d WHERE d.user_id = u.id),
		  (SELECT MIN(d.created_at) FROM device_tokens d WHERE d.user_id = u.id),
		  (SELECT COUNT(*) FROM key_invites k WHERE k.user_id = u.id
		     AND k.used_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > ?))
		FROM users u ORDER BY u.created_at DESC`, now)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []User{}
	for rows.Next() {
		var u User
		var joinedAt sql.NullInt64
		var pending int
		if err := rows.Scan(&u.ID, &u.Label, &u.CreatedAt, &u.Devices, &joinedAt, &pending); err != nil {
			return nil, err
		}
		if joinedAt.Valid {
			j := joinedAt.Int64
			u.JoinedAt = &j
		}
		u.Pending = pending > 0
		out = append(out, u)
	}
	return out, rows.Err()
}

func (db *DB) userExists(id string) bool {
	var x int
	return db.sql.QueryRow("SELECT 1 FROM users WHERE id = ?", id).Scan(&x) == nil
}

// createKeyInvite stores a client-wrapped key under a client-derived id.
func (db *DB) createKeyInvite(id, userID, wrapped string, expiresAt int64) error {
	var exp any
	if expiresAt > 0 {
		exp = expiresAt
	}
	_, err := db.sql.Exec(
		"INSERT INTO key_invites(id, user_id, wrapped, created_at, expires_at) VALUES(?, ?, ?, ?, ?)",
		id, userID, wrapped, time.Now().Unix(), exp,
	)
	return err
}

type KeyInvite struct {
	ID      string
	UserID  string
	Wrapped string
	Used    bool
	Expired bool
}

func (db *DB) getKeyInvite(id string) (KeyInvite, bool, error) {
	var ki KeyInvite
	var used, exp sql.NullInt64
	err := db.sql.QueryRow(
		"SELECT id, user_id, wrapped, used_at, expires_at FROM key_invites WHERE id = ?", id,
	).Scan(&ki.ID, &ki.UserID, &ki.Wrapped, &used, &exp)
	if err == sql.ErrNoRows {
		return KeyInvite{}, false, nil
	}
	if err != nil {
		return KeyInvite{}, false, err
	}
	ki.Used = used.Valid
	ki.Expired = exp.Valid && time.Now().Unix() > exp.Int64
	return ki, true, nil
}

// claimKeyInvite marks an unused, unexpired invite as used (single-use) and mints
// a device token for its user. Returns the plaintext token (shown once). ok=false
// (no error) if the invite is unknown, used, expired, or lost a claim race.
func (db *DB) claimKeyInvite(id, deviceLabel string) (string, bool, error) {
	ki, found, err := db.getKeyInvite(id)
	if err != nil || !found || ki.Used || ki.Expired {
		return "", false, err
	}
	res, err := db.sql.Exec("UPDATE key_invites SET used_at = ? WHERE id = ? AND used_at IS NULL", time.Now().Unix(), id)
	if err != nil {
		return "", false, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return "", false, nil // already claimed
	}
	tok, err := randToken()
	if err != nil {
		return "", false, err
	}
	_, err = db.sql.Exec(
		"INSERT INTO device_tokens(token_hash, user_id, label, created_at) VALUES(?, ?, ?, ?)",
		hashToken(tok), ki.UserID, deviceLabel, time.Now().Unix(),
	)
	if err != nil {
		return "", false, err
	}
	return tok, true, nil
}

func (db *DB) deviceTokenValid(token string) bool {
	var x int
	return db.sql.QueryRow("SELECT 1 FROM device_tokens WHERE token_hash = ?", hashToken(token)).Scan(&x) == nil
}

// deviceTokenUser returns the user a device token belongs to (for self-service
// "add a device"). ok=false for unknown or legacy (non-device) tokens.
func (db *DB) deviceTokenUser(token string) (string, bool) {
	var uid string
	if db.sql.QueryRow("SELECT user_id FROM device_tokens WHERE token_hash = ?", hashToken(token)).Scan(&uid) != nil {
		return "", false
	}
	return uid, true
}

// ---- roster + threads (see docs/threads-and-dms.md) ---------------------

// RosterEntry is one discoverable person: their label + ECDH public key (used to
// wrap thread/instance keys to them) + their profile avatar blob id (if set).
type RosterEntry struct {
	UserID    string `json:"user_id"`
	Label     string `json:"label"`
	PublicKey string `json:"public_key"`
	Avatar    string `json:"avatar,omitempty"`
	IsAgent   bool   `json:"is_agent,omitempty"` // an agent/bot, not a person
}

func (db *DB) setUserPublicKey(userID, pub string) error {
	_, err := db.sql.Exec("UPDATE users SET public_key = ? WHERE id = ?", pub, userID)
	return err
}

// setUserAgent flags a user as an agent (bot) so the UI can badge it. Purely
// cosmetic — it confers no extra permission.
func (db *DB) setUserAgent(userID string) error {
	_, err := db.sql.Exec("UPDATE users SET is_agent = 1 WHERE id = ?", userID)
	return err
}

// BotConfig is an agent's console-managed settings (see bot_configs).
type BotConfig struct {
	Model        string `json:"model"`
	SystemPrompt string `json:"system_prompt"`
	Docs         string `json:"docs"`
}

func (db *DB) setBotConfig(userID, model, systemPrompt, docs string) error {
	_, err := db.sql.Exec(
		`INSERT INTO bot_configs(user_id, model, system_prompt, docs, updated_at) VALUES(?, ?, ?, ?, ?)
		 ON CONFLICT(user_id) DO UPDATE SET model = excluded.model, system_prompt = excluded.system_prompt, docs = excluded.docs, updated_at = excluded.updated_at`,
		userID, model, systemPrompt, docs, time.Now().Unix(),
	)
	return err
}

// botConfig returns an agent's config (ok=false if none has been set).
func (db *DB) botConfig(userID string) (BotConfig, bool, error) {
	var c BotConfig
	err := db.sql.QueryRow("SELECT model, system_prompt, docs FROM bot_configs WHERE user_id = ?", userID).
		Scan(&c.Model, &c.SystemPrompt, &c.Docs)
	if err == sql.ErrNoRows {
		return c, false, nil
	}
	return c, err == nil, err
}

func (db *DB) setAvatar(userID, blobID string) error {
	var b any
	if blobID != "" {
		b = blobID
	}
	_, err := db.sql.Exec("UPDATE users SET avatar_blob = ? WHERE id = ?", b, userID)
	return err
}

// roster lists everyone who has joined (registered a public key). Open roster:
// any member may read it to start a thread with anyone.
func (db *DB) roster() ([]RosterEntry, error) {
	rows, err := db.sql.Query(
		"SELECT id, label, public_key, COALESCE(avatar_blob, ''), COALESCE(is_agent, 0) FROM users WHERE public_key IS NOT NULL AND public_key <> '' ORDER BY label",
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []RosterEntry{}
	for rows.Next() {
		var e RosterEntry
		var isAgent int
		if err := rows.Scan(&e.UserID, &e.Label, &e.PublicKey, &e.Avatar, &isAgent); err != nil {
			return nil, err
		}
		e.IsAgent = isAgent != 0
		out = append(out, e)
	}
	return out, rows.Err()
}

// ---- instance key (shared key for all-members content, e.g. avatars) ----

// instanceKeyFor returns the caller's wrapped copy of the instance key (if any).
func (db *DB) instanceKeyFor(userID string) (string, bool, error) {
	var w string
	err := db.sql.QueryRow("SELECT wrapped FROM instance_keys WHERE user_id = ?", userID).Scan(&w)
	if err == sql.ErrNoRows {
		return "", false, nil
	}
	return w, err == nil, err
}

// instanceKeyHolders lists user ids that already hold a wrapped instance key, so
// a member who has it only re-wraps to those who don't (bootstrap + reconcile).
func (db *DB) instanceKeyHolders() ([]string, error) {
	rows, err := db.sql.Query("SELECT user_id FROM instance_keys")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var u string
		if err := rows.Scan(&u); err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

func (db *DB) grantInstanceKey(userID, wrapped string) error {
	_, err := db.sql.Exec(
		"INSERT INTO instance_keys(user_id, wrapped) VALUES(?, ?) ON CONFLICT(user_id) DO UPDATE SET wrapped = excluded.wrapped",
		userID, wrapped,
	)
	return err
}

type Thread struct {
	ID        string `json:"id"`
	Kind      string `json:"kind"` // self | dm | group
	NameBlob  string `json:"name_blob,omitempty"`
	CreatedAt int64  `json:"created_at"`
	// Wrapped is this thread's key, wrapped to the requesting user (set only by
	// threadsForUser, so the client can unwrap and decrypt in one round trip).
	Wrapped string `json:"wrapped,omitempty"`
	// Members lists the thread's user ids (so the client can label a DM by the
	// other person and render group membership).
	Members []string `json:"members,omitempty"`
	// LastBlob/LastAt are the most recent message's ciphertext + time, so the
	// chat list can show a (client-decrypted) preview without opening the thread.
	LastBlob string `json:"last_blob,omitempty"`
	LastAt   int64  `json:"last_at,omitempty"`
	// Avatar is the group photo's blob id (encrypted with the thread key).
	Avatar string `json:"avatar,omitempty"`
	// Hidden is true when the requesting user has closed (hidden) this chat.
	Hidden bool `json:"hidden,omitempty"`
}

// ThreadMemberKey pairs a member with the thread key wrapped to their pubkey.
type ThreadMemberKey struct {
	UserID  string `json:"user_id"`
	Wrapped string `json:"wrapped"`
}

// createThread creates a thread with its members and their wrapped key blobs in
// one transaction. nameBlob is the client-encrypted group name ("" for dm/self).
func (db *DB) createThread(kind, nameBlob string, members []ThreadMemberKey) (string, error) {
	id, err := randToken()
	if err != nil {
		return "", err
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	now := time.Now().Unix()
	var nb any
	if nameBlob != "" {
		nb = nameBlob
	}
	if _, err := tx.Exec("INSERT INTO threads(id, kind, name_blob, created_at) VALUES(?, ?, ?, ?)", id, kind, nb, now); err != nil {
		return "", err
	}
	for _, m := range members {
		if _, err := tx.Exec("INSERT INTO thread_members(thread_id, user_id, created_at) VALUES(?, ?, ?)", id, m.UserID, now); err != nil {
			return "", err
		}
		if _, err := tx.Exec("INSERT INTO thread_keys(thread_id, user_id, wrapped) VALUES(?, ?, ?)", id, m.UserID, m.Wrapped); err != nil {
			return "", err
		}
	}
	return id, tx.Commit()
}

// addThreadMember adds (or re-keys) one member of an existing thread.
func (db *DB) addThreadMember(threadID, userID, wrapped string) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	now := time.Now().Unix()
	if _, err := tx.Exec("INSERT OR IGNORE INTO thread_members(thread_id, user_id, created_at) VALUES(?, ?, ?)", threadID, userID, now); err != nil {
		return err
	}
	if _, err := tx.Exec("INSERT OR REPLACE INTO thread_keys(thread_id, user_id, wrapped) VALUES(?, ?, ?)", threadID, userID, wrapped); err != nil {
		return err
	}
	return tx.Commit()
}

func (db *DB) threadMember(threadID, userID string) bool {
	var x int
	return db.sql.QueryRow("SELECT 1 FROM thread_members WHERE thread_id = ? AND user_id = ?", threadID, userID).Scan(&x) == nil
}

// messageInThread reports whether message id lives in threadID. Binds a
// reaction/edit to the thread the client names (membership is checked
// separately), so a member of one thread can't react to or edit messages in a
// thread they don't belong to.
func (db *DB) messageInThread(id int64, threadID string) bool {
	var x int
	return db.sql.QueryRow("SELECT 1 FROM messages WHERE id = ? AND thread_id = ?", id, threadID).Scan(&x) == nil
}

// threadKind returns a thread's kind ("self"/"dm"/"group"), or "" if unknown.
func (db *DB) threadKind(threadID string) string {
	var k string
	if db.sql.QueryRow("SELECT kind FROM threads WHERE id = ?", threadID).Scan(&k) != nil {
		return ""
	}
	return k
}

// deleteThread removes a thread and its membership/key rows. Used to roll back a
// DM thread that lost the dedupe race (see postThread).
func (db *DB) deleteThread(id string) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, q := range []string{
		"DELETE FROM thread_keys WHERE thread_id = ?",
		"DELETE FROM thread_members WHERE thread_id = ?",
		"DELETE FROM threads WHERE id = ?",
	} {
		if _, err := tx.Exec(q, id); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// wrappedKeyFor returns a member's wrapped thread key (to unwrap client-side).
func (db *DB) wrappedKeyFor(threadID, userID string) (string, bool, error) {
	var w string
	err := db.sql.QueryRow("SELECT wrapped FROM thread_keys WHERE thread_id = ? AND user_id = ?", threadID, userID).Scan(&w)
	if err == sql.ErrNoRows {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return w, true, nil
}

// threadsForUser lists the threads a user belongs to (their chat list), each
// with the thread key wrapped to that user and the member id list.
func (db *DB) threadsForUser(userID string) ([]Thread, error) {
	rows, err := db.sql.Query(`
		SELECT t.id, t.kind, COALESCE(t.name_blob, ''), t.created_at, COALESCE(k.wrapped, ''),
		  COALESCE((SELECT blob FROM messages WHERE thread_id = t.id ORDER BY id DESC LIMIT 1), ''),
		  COALESCE((SELECT created_at FROM messages WHERE thread_id = t.id ORDER BY id DESC LIMIT 1), 0),
		  COALESCE(t.avatar_blob, ''),
		  EXISTS(SELECT 1 FROM hidden_threads h WHERE h.thread_id = t.id AND h.user_id = m.user_id)
		FROM threads t
		JOIN thread_members m ON m.thread_id = t.id
		LEFT JOIN thread_keys k ON k.thread_id = t.id AND k.user_id = m.user_id
		WHERE m.user_id = ?
		ORDER BY COALESCE((SELECT MAX(created_at) FROM messages WHERE thread_id = t.id), t.created_at) DESC,
		         t.created_at DESC`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Thread{}
	for rows.Next() {
		var t Thread
		if err := rows.Scan(&t.ID, &t.Kind, &t.NameBlob, &t.CreatedAt, &t.Wrapped, &t.LastBlob, &t.LastAt, &t.Avatar, &t.Hidden); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for i := range out {
		if out[i].Members, err = db.memberUserIDs(out[i].ID); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// removeThreadMember drops a user from a thread (their membership + key copy).
// Note: the thread key isn't rotated, so this stops the server delivering future
// messages to them, but isn't forward-secret (rekey-on-leave is deferred).
func (db *DB) removeThreadMember(threadID, userID string) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec("DELETE FROM thread_members WHERE thread_id = ? AND user_id = ?", threadID, userID); err != nil {
		return err
	}
	if _, err := tx.Exec("DELETE FROM thread_keys WHERE thread_id = ? AND user_id = ?", threadID, userID); err != nil {
		return err
	}
	return tx.Commit()
}

// setThreadHidden closes (hidden=true) or reopens (hidden=false) a chat for one
// user — a per-user marker, synced across their devices via getThreads.
func (db *DB) setThreadHidden(userID, threadID string, hidden bool) error {
	if hidden {
		_, err := db.sql.Exec(
			"INSERT OR IGNORE INTO hidden_threads(user_id, thread_id) VALUES(?, ?)", userID, threadID,
		)
		return err
	}
	_, err := db.sql.Exec("DELETE FROM hidden_threads WHERE user_id = ? AND thread_id = ?", userID, threadID)
	return err
}

// clearThreadHidden reopens a thread for every user who had closed it — called on
// new activity so a closed chat returns to the list when it's messaged.
func (db *DB) clearThreadHidden(threadID string) error {
	_, err := db.sql.Exec("DELETE FROM hidden_threads WHERE thread_id = ?", threadID)
	return err
}

// setThreadName updates a group's (client-encrypted) name. Server-blind.
func (db *DB) setThreadName(threadID, nameBlob string) error {
	_, err := db.sql.Exec("UPDATE threads SET name_blob = ? WHERE id = ?", nameBlob, threadID)
	return err
}

// setThreadAvatar sets a group's photo (an encrypted blob id, or "" to clear).
func (db *DB) setThreadAvatar(threadID, blobID string) error {
	var b any
	if blobID != "" {
		b = blobID
	}
	_, err := db.sql.Exec("UPDATE threads SET avatar_blob = ? WHERE id = ?", b, threadID)
	return err
}

// memberUserIDs returns the user ids in a thread (for fan-out / rekey).
func (db *DB) memberUserIDs(threadID string) ([]string, error) {
	rows, err := db.sql.Query("SELECT user_id FROM thread_members WHERE thread_id = ?", threadID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var u string
		if err := rows.Scan(&u); err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

// dmThreadFor returns the existing DM thread between two users, if any (so DMs
// are deduped — exactly one per pair).
func (db *DB) dmThreadFor(a, b string) (string, bool, error) {
	lo, hi := a, b
	if lo > hi {
		lo, hi = hi, lo
	}
	var id string
	err := db.sql.QueryRow("SELECT thread_id FROM dm_pairs WHERE user_a = ? AND user_b = ?", lo, hi).Scan(&id)
	if err == sql.ErrNoRows {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return id, true, nil
}

func (db *DB) recordDMPair(a, b, threadID string) error {
	lo, hi := a, b
	if lo > hi {
		lo, hi = hi, lo
	}
	_, err := db.sql.Exec("INSERT INTO dm_pairs(user_a, user_b, thread_id) VALUES(?, ?, ?)", lo, hi, threadID)
	return err
}

// ---- messages -----------------------------------------------------------

type Message struct {
	ID        int64          `json:"id"`
	CreatedAt int64          `json:"created_at"`
	Blob      string         `json:"blob"`
	EditedAt  int64          `json:"edited_at,omitempty"`
	Reactions []ReactionView `json:"reactions,omitempty"`
}

func (db *DB) insertMessage(threadID, blob, authorHash string) (Message, error) {
	now := time.Now().Unix()
	res, err := db.sql.Exec(
		"INSERT INTO messages(created_at, blob, author_hash, thread_id) VALUES(?, ?, ?, ?)", now, blob, authorHash, threadID,
	)
	if err != nil {
		return Message{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return Message{}, err
	}
	// New activity reopens the thread for anyone who'd closed it (best-effort).
	_ = db.clearThreadHidden(threadID)
	return Message{ID: id, CreatedAt: now, Blob: blob}, nil
}

// editMessage replaces a message's ciphertext in place, but only if authorHash
// matches the original sender and the message is still within the edit window.
// Both checks live in the WHERE clause so they're enforced atomically by the DB,
// never by client-supplied claims. Returns ok=false (no error) when the edit is
// not permitted — wrong author, too old, or unknown id.
func (db *DB) editMessage(id int64, blob, authorHash string, window time.Duration) (Message, bool, error) {
	now := time.Now()
	cutoff := now.Add(-window).Unix()
	res, err := db.sql.Exec(
		"UPDATE messages SET blob = ?, edited_at = ? WHERE id = ? AND author_hash = ? AND created_at >= ?",
		blob, now.Unix(), id, authorHash, cutoff,
	)
	if err != nil {
		return Message{}, false, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return Message{}, false, err
	}
	if n == 0 {
		return Message{}, false, nil
	}
	return Message{ID: id, Blob: blob, EditedAt: now.Unix()}, true, nil
}

// deleteMessage hard-deletes a message (and its reactions) if authorHash is the
// author — unsend-style, so the ciphertext is actually gone, not just hidden.
// Returns whether a row was removed (false = not the author / unknown id).
func (db *DB) deleteMessage(id int64, authorHash string) (bool, error) {
	tx, err := db.sql.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	res, err := tx.Exec("DELETE FROM messages WHERE id = ? AND author_hash = ?", id, authorHash)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	if n == 0 {
		return false, tx.Commit()
	}
	if _, err := tx.Exec("DELETE FROM reactions WHERE message_id = ?", id); err != nil {
		return false, err
	}
	return true, tx.Commit()
}

// messagesBefore returns the `limit` messages immediately older than `before`
// (id < before), ascending — used to paginate history upward.
func (db *DB) messagesBefore(threadID string, before int64, limit int) ([]Message, error) {
	rows, err := db.sql.Query(
		"SELECT id, created_at, blob, COALESCE(edited_at, 0) FROM (SELECT id, created_at, blob, edited_at FROM messages WHERE thread_id = ? AND id < ? ORDER BY id DESC LIMIT ?) ORDER BY id ASC",
		threadID, before, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Message{}
	for rows.Next() {
		var m Message
		if err := rows.Scan(&m.ID, &m.CreatedAt, &m.Blob, &m.EditedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// messagesAfter returns messages with id > after (ascending). When after is 0,
// it returns the most recent `limit` messages instead of the entire history.
func (db *DB) messagesAfter(threadID string, after int64, limit int) ([]Message, error) {
	var rows *sql.Rows
	var err error
	if after == 0 {
		rows, err = db.sql.Query(
			"SELECT id, created_at, blob, COALESCE(edited_at, 0) FROM (SELECT id, created_at, blob, edited_at FROM messages WHERE thread_id = ? ORDER BY id DESC LIMIT ?) ORDER BY id ASC",
			threadID, limit,
		)
	} else {
		rows, err = db.sql.Query(
			"SELECT id, created_at, blob, COALESCE(edited_at, 0) FROM messages WHERE thread_id = ? AND id > ? ORDER BY id ASC LIMIT ?",
			threadID, after, limit,
		)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Message{}
	for rows.Next() {
		var m Message
		if err := rows.Scan(&m.ID, &m.CreatedAt, &m.Blob, &m.EditedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// ---- blobs (encrypted attachments) --------------------------------------
//
// An uploaded file is encrypted in the browser before it ever reaches here, so
// the server stores only opaque bytes — no filename, type, or content. The
// referencing message (also encrypted) carries the metadata.

func (db *DB) putBlob(id string, data []byte) error {
	_, err := db.sql.Exec(
		"INSERT INTO blobs(id, data, size, created_at) VALUES(?, ?, ?, ?)",
		id, data, len(data), time.Now().Unix(),
	)
	return err
}

// getBlob returns the stored bytes, or (nil, nil) if the id is unknown.
func (db *DB) getBlob(id string) ([]byte, error) {
	var data []byte
	err := db.sql.QueryRow("SELECT data FROM blobs WHERE id = ?", id).Scan(&data)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return data, nil
}

// ---- reactions ----------------------------------------------------------
//
// A reaction is (message_id, token, emoji). The emoji is stored in the clear so
// the server can count and de-duplicate them; message content stays encrypted.
// The token identifies the reactor for toggling, never their screen name.

// ReactionCount is an emoji and how many people used it (for live broadcast).
type ReactionCount struct {
	Emoji string `json:"emoji"`
	Count int    `json:"count"`
}

// ReactionView adds whether the requesting token is one of the reactors.
type ReactionView struct {
	Emoji string `json:"emoji"`
	Count int    `json:"count"`
	Mine  bool   `json:"mine"`
}

// Reactions are keyed by `actor` — a stable per-user id, so all a person's
// devices share one reaction (and can't double-count). Stored in the legacy
// `token` column.
func (db *DB) addReaction(messageID int64, actor, emoji string) error {
	_, err := db.sql.Exec(
		"INSERT OR IGNORE INTO reactions(message_id, token, emoji, created_at) VALUES(?, ?, ?, ?)",
		messageID, actor, emoji, time.Now().Unix(),
	)
	return err
}

func (db *DB) removeReaction(messageID int64, actor, emoji string) error {
	_, err := db.sql.Exec(
		"DELETE FROM reactions WHERE message_id = ? AND token = ? AND emoji = ?",
		messageID, actor, emoji,
	)
	return err
}

// reactionCounts returns the per-emoji totals for one message, oldest emoji first.
func (db *DB) reactionCounts(messageID int64) ([]ReactionCount, error) {
	rows, err := db.sql.Query(
		"SELECT emoji, COUNT(*) FROM reactions WHERE message_id = ? GROUP BY emoji ORDER BY MIN(created_at)",
		messageID,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []ReactionCount{}
	for rows.Next() {
		var rc ReactionCount
		if err := rows.Scan(&rc.Emoji, &rc.Count); err != nil {
			return nil, err
		}
		out = append(out, rc)
	}
	return out, rows.Err()
}

// reactionsForMessages returns per-message reaction views for the given message
// ids, flagging which emojis the supplied token reacted with (for the toggle UI).
func (db *DB) reactionsForMessages(ids []int64, actor string) (map[int64][]ReactionView, error) {
	out := map[int64][]ReactionView{}
	if len(ids) == 0 {
		return out, nil
	}
	ph := make([]string, len(ids))
	args := make([]any, 0, len(ids)+1)
	args = append(args, actor) // first ? in the CASE expression (mine = this user)
	for i, id := range ids {
		ph[i] = "?"
		args = append(args, id)
	}
	q := "SELECT message_id, emoji, COUNT(*), " +
		"SUM(CASE WHEN token = ? THEN 1 ELSE 0 END) " +
		"FROM reactions WHERE message_id IN (" + strings.Join(ph, ",") + ") " +
		"GROUP BY message_id, emoji ORDER BY MIN(created_at)"
	rows, err := db.sql.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var mid int64
		var rv ReactionView
		var mine int
		if err := rows.Scan(&mid, &rv.Emoji, &rv.Count, &mine); err != nil {
			return nil, err
		}
		rv.Mine = mine > 0
		out[mid] = append(out[mid], rv)
	}
	return out, rows.Err()
}
