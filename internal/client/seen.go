package client

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
)

// What a bot has already dealt with: the id of the last message handled in each
// thread, kept beside its session so both follow the worker (sessiondb.go).
// Only ids: a thread id and a message number say nothing about what was said.

// SeenPathFor is where the ids of a session kept in a file of its own go. For a
// "<file>.db#<name>" session they're a row in the same database instead.
func SeenPathFor(sessionPath string) string { return sessionPath + ".seen.json" }

const createSeen = `CREATE TABLE IF NOT EXISTS seen (name TEXT PRIMARY KEY, ids TEXT NOT NULL)`

// LoadSeen returns nil when nothing has ever been saved.
func LoadSeen(sessionPath string) (map[string]int64, error) {
	var raw []byte
	if file, name, ok := splitDBSessionPath(sessionPath); ok {
		db, err := openSessionDB(file)
		if err != nil {
			return nil, err
		}
		defer db.Close()
		if _, err := db.Exec(createSeen); err != nil {
			return nil, err
		}
		if err := db.QueryRow(`SELECT ids FROM seen WHERE name = ?`, name).Scan(&raw); err == sql.ErrNoRows {
			return nil, nil
		} else if err != nil {
			return nil, err
		}
	} else {
		var err error
		if raw, err = os.ReadFile(SeenPathFor(sessionPath)); os.IsNotExist(err) {
			return nil, nil
		} else if err != nil {
			return nil, err
		}
	}
	ids := map[string]int64{}
	if err := json.Unmarshal(raw, &ids); err != nil {
		return nil, fmt.Errorf("client: bad seen ids for %s: %w", sessionPath, err)
	}
	return ids, nil
}

// SaveSeen replaces them.
func SaveSeen(sessionPath string, ids map[string]int64) error {
	raw, err := json.Marshal(ids)
	if err != nil {
		return err
	}
	file, name, ok := splitDBSessionPath(sessionPath)
	if !ok {
		// Written aside and moved, so a stop halfway leaves the old ones.
		path := SeenPathFor(sessionPath)
		if err := os.WriteFile(path+".new", raw, 0o600); err != nil {
			return err
		}
		return os.Rename(path+".new", path)
	}
	db, err := openSessionDB(file)
	if err != nil {
		return err
	}
	defer db.Close()
	if _, err := db.Exec(createSeen); err != nil {
		return err
	}
	_, err = db.Exec(`INSERT INTO seen (name, ids) VALUES (?, ?)
		ON CONFLICT(name) DO UPDATE SET ids = excluded.ids`, name, string(raw))
	return err
}
