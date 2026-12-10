package fleet

import (
	"database/sql"
	"testing"
	"time"

	"lchat/internal/release"

	_ "modernc.org/sqlite"
)

// 🤖 testInstanceDB stands in for a space's database in the fleet tests. The
// fleet code reads other spaces' files directly (head counts, setup state,
// update prefs), so its tests need a file with the tables it reads — but the
// space's real schema lives with the messenger, which these tests can't
// reach. This is the slice the fleet reads: users, threads, messages and
// config. The messenger's own tests run controlapi.ReadStatus against the
// real schema, so a renamed column there still fails a test.
type testInstanceDB struct{ sql *sql.DB }

func openTestInstanceDB(path string) (*testInstanceDB, error) {
	conn, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	if _, err := conn.Exec(`
		CREATE TABLE IF NOT EXISTS users(id TEXT PRIMARY KEY, created_at INTEGER, is_agent INTEGER);
		CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY, kind TEXT, created_at INTEGER);
		CREATE TABLE IF NOT EXISTS messages(id INTEGER PRIMARY KEY);
		CREATE TABLE IF NOT EXISTS config(key TEXT PRIMARY KEY, value TEXT NOT NULL);`); err != nil {
		conn.Close()
		return nil, err
	}
	return &testInstanceDB{conn}, nil
}

func (db *testInstanceDB) setConfig(k, v string) error {
	_, err := db.sql.Exec(`INSERT INTO config(key, value) VALUES(?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value`, k, v)
	return err
}

func (db *testInstanceDB) setUpdateChannel(c string) error { return db.setConfig("update_channel", c) }

func (db *testInstanceDB) setSetupComplete(on bool) error {
	if on {
		return db.setConfig("setup_complete", "1")
	}
	return db.setConfig("setup_complete", "0")
}

// eventually polls cond for up to five seconds, failing the test if it never
// holds.
func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

// The updater tests exercise every channel rung (bake windows, promotion,
// per-space picks), so they run with release.EdgeOnly off, as the root
// package's tests do (internal/messenger/edgeonly_test.go there).
func init() { release.EdgeOnly = false }
