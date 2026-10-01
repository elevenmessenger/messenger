package client

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"

	_ "modernc.org/sqlite"
)

// A session path of the form "<file>.db#<name>" keeps the session as one row
// of a SQLite file instead of as a JSON file of its own.
//
// Why: a bot sidecar on CARLOS is a worker whose ONLY durable state is its
// SQLite database — the platform replicates /data/<sidecar host>.db to object
// storage while the worker runs and restores it wherever the worker next
// wakes, but a loose session.json stays on whichever box wrote it. The
// session is the bot's identity (device token + private key) and the invite
// that minted it is one-time, so a session that doesn't follow the worker is
// a bot that can never come back (carlosframework/platform#191). Pointing
// LCHAT_SESSION / LCHAT_ELEVEN_SESSION at the worker's own database fixes
// that without the platform learning anything about bots.
//
// The private key in that row is exactly as sensitive as the JSON file it
// replaces, and it rides to the sidecar's own replica — the same place the
// platform already parks every instance database. It never reaches the
// lchat server process.
func splitDBSessionPath(path string) (file, name string, ok bool) {
	i := strings.LastIndex(path, "#")
	if i <= 0 || i == len(path)-1 || !strings.HasSuffix(path[:i], ".db") {
		return "", "", false
	}
	return path[:i], path[i+1:], true
}

func openSessionDB(file string) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file:"+file+"?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS sessions (
		name TEXT PRIMARY KEY,
		session TEXT NOT NULL
	)`); err != nil {
		db.Close()
		return nil, fmt.Errorf("client: session db %s: %w", file, err)
	}
	return db, nil
}

func loadDBSession(file, name string) (*Session, error) {
	db, err := openSessionDB(file)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	var raw string
	err = db.QueryRow(`SELECT session FROM sessions WHERE name = ?`, name).Scan(&raw)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var s Session
	if err := json.Unmarshal([]byte(raw), &s); err != nil {
		return nil, fmt.Errorf("client: bad session %s#%s: %w", file, name, err)
	}
	if s.Token == "" || s.UserPriv == "" {
		return nil, fmt.Errorf("client: session %s#%s is missing token or key", file, name)
	}
	return &s, nil
}

func (s *Session) saveDB(file, name string) error {
	db, err := openSessionDB(file)
	if err != nil {
		return err
	}
	defer db.Close()
	raw, err := json.Marshal(s)
	if err != nil {
		return err
	}
	_, err = db.Exec(`INSERT INTO sessions (name, session) VALUES (?, ?)
		ON CONFLICT(name) DO UPDATE SET session = excluded.session`, name, string(raw))
	return err
}
