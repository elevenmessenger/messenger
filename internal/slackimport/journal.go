package slackimport

import (
	"crypto/sha256"
	"database/sql"
	"fmt"
	"io"
	"time"

	"golang.org/x/crypto/hkdf"
	_ "modernc.org/sqlite"

	"lchat/internal/e2ee"
)

// Journal is the import's local resume state: a SQLite file beside the export
// recording what has already been minted, created, uploaded, and posted — so a
// killed import (laptop sleep, Slack 429, Wi-Fi) resumes exactly, instead of
// re-posting 40k messages the server has no way to dedupe (every re-encryption
// is fresh ciphertext).
//
// Ghost session secrets are sealed under a key derived from the admin token,
// which is supplied per run and never stored — the journal at rest is mapping
// state, not credentials. (The honest bound is unchanged: the machine running
// the import holds the export plaintext anyway.)
type Journal struct {
	db  *sql.DB
	key []byte
}

// ghostSecrets is what a ghost row seals: enough to reconstruct the member
// session on resume.
type ghostSecrets struct {
	Token string `json:"token"`
	Pub   string `json:"pub"`
	Priv  string `json:"priv"`
}

// OpenJournal opens (or creates) the journal at path. The admin token derives
// the sealing key, so resuming requires the same token.
func OpenJournal(path, adminToken string) (*Journal, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, fmt.Errorf("slackimport: journal: %w", err)
	}
	key := make([]byte, 32)
	if _, err := io.ReadFull(hkdf.New(sha256.New, []byte(adminToken), nil, []byte("eleven-import-journal")), key); err != nil {
		return nil, err
	}
	j := &Journal{db: db, key: key}
	for _, stmt := range []string{
		`CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS ghosts(slack_id TEXT PRIMARY KEY, user_id TEXT NOT NULL,
		   name TEXT NOT NULL, sealed TEXT NOT NULL, claim_link TEXT NOT NULL DEFAULT '',
		   created_at INTEGER NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS threads(channel_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS messages(channel_id TEXT NOT NULL, ts TEXT NOT NULL,
		   message_id INTEGER NOT NULL, name TEXT NOT NULL, snippet TEXT NOT NULL,
		   reactions_done INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(channel_id, ts))`,
		`CREATE TABLE IF NOT EXISTS blobs(file_id TEXT PRIMARY KEY, blob_id TEXT NOT NULL)`,
	} {
		if _, err := db.Exec(stmt); err != nil {
			return nil, fmt.Errorf("slackimport: journal: %w", err)
		}
	}
	return j, nil
}

func (j *Journal) Close() error { return j.db.Close() }

// Meta gets/sets a journal-scoped fact (export fingerprint, instance base) so
// a resume against the wrong export or space fails loudly instead of weirdly.
func (j *Journal) Meta(k string) string {
	var v string
	_ = j.db.QueryRow("SELECT v FROM meta WHERE k = ?", k).Scan(&v)
	return v
}

func (j *Journal) SetMeta(k, v string) error {
	_, err := j.db.Exec("INSERT INTO meta(k, v) VALUES(?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v", k, v)
	return err
}

func (j *Journal) putGhost(slackID, userID, name string, secrets ghostSecrets) error {
	sealed, err := e2ee.EncryptJSON(j.key, secrets)
	if err != nil {
		return err
	}
	_, err = j.db.Exec(
		"INSERT INTO ghosts(slack_id, user_id, name, sealed, created_at) VALUES(?, ?, ?, ?, ?)",
		slackID, userID, name, sealed, time.Now().Unix())
	return err
}

func (j *Journal) getGhost(slackID string) (userID, name string, secrets ghostSecrets, ok bool, err error) {
	var sealed string
	row := j.db.QueryRow("SELECT user_id, name, sealed FROM ghosts WHERE slack_id = ?", slackID)
	if scanErr := row.Scan(&userID, &name, &sealed); scanErr == sql.ErrNoRows {
		return "", "", ghostSecrets{}, false, nil
	} else if scanErr != nil {
		return "", "", ghostSecrets{}, false, scanErr
	}
	if err := e2ee.DecryptJSON(j.key, sealed, &secrets); err != nil {
		return "", "", ghostSecrets{}, false,
			fmt.Errorf("slackimport: journal ghost %s won't unseal — resuming with a different admin token?", slackID)
	}
	return userID, name, secrets, true, nil
}

func (j *Journal) setClaimLink(slackID, link string) error {
	_, err := j.db.Exec("UPDATE ghosts SET claim_link = ? WHERE slack_id = ?", link, slackID)
	return err
}

func (j *Journal) claimLink(slackID string) string {
	var link string
	_ = j.db.QueryRow("SELECT claim_link FROM ghosts WHERE slack_id = ?", slackID).Scan(&link)
	return link
}

func (j *Journal) putThread(channelID, threadID string) error {
	_, err := j.db.Exec("INSERT INTO threads(channel_id, thread_id) VALUES(?, ?)", channelID, threadID)
	return err
}

func (j *Journal) getThread(channelID string) (string, bool) {
	var id string
	if j.db.QueryRow("SELECT thread_id FROM threads WHERE channel_id = ?", channelID).Scan(&id) != nil {
		return "", false
	}
	return id, true
}

func (j *Journal) putMessage(channelID, ts string, messageID int64, name, snippet string) error {
	_, err := j.db.Exec(
		"INSERT INTO messages(channel_id, ts, message_id, name, snippet) VALUES(?, ?, ?, ?, ?)",
		channelID, ts, messageID, name, snippet)
	return err
}

// getMessage returns a posted message's server id + reply context.
func (j *Journal) getMessage(channelID, ts string) (id int64, name, snippet string, reactionsDone, ok bool) {
	var done int
	row := j.db.QueryRow(
		"SELECT message_id, name, snippet, reactions_done FROM messages WHERE channel_id = ? AND ts = ?",
		channelID, ts)
	if row.Scan(&id, &name, &snippet, &done) != nil {
		return 0, "", "", false, false
	}
	return id, name, snippet, done == 1, true
}

func (j *Journal) markReactionsDone(channelID, ts string) error {
	_, err := j.db.Exec("UPDATE messages SET reactions_done = 1 WHERE channel_id = ? AND ts = ?", channelID, ts)
	return err
}

func (j *Journal) putBlob(fileID, blobID string) error {
	_, err := j.db.Exec("INSERT INTO blobs(file_id, blob_id) VALUES(?, ?)", fileID, blobID)
	return err
}

func (j *Journal) getBlob(fileID string) (string, bool) {
	var id string
	if j.db.QueryRow("SELECT blob_id FROM blobs WHERE file_id = ?", fileID).Scan(&id) != nil {
		return "", false
	}
	return id, true
}
