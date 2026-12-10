package fleet

import (
	"bytes"
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A snapshot taken while a WAL-mode database has uncheckpointed writes must
// carry them, leave nothing behind in the data dir, and open as a sound
// database on its own.
func TestSnapshotServiceDB(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "push.db")
	live, err := sql.Open("sqlite", "file:"+dbPath+"?_pragma=journal_mode(WAL)")
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	live.SetMaxOpenConns(1)
	if _, err := live.Exec("CREATE TABLE tokens(id INTEGER PRIMARY KEY, label TEXT)"); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 50; i++ {
		if _, err := live.Exec("INSERT INTO tokens(label) VALUES (?)", "space"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := os.Stat(dbPath + "-wal"); err != nil {
		t.Fatalf("expected a live WAL beside the db: %v", err)
	}

	var buf bytes.Buffer
	n, err := snapshotServiceDB(dbPath, &buf)
	if err != nil {
		t.Fatal(err)
	}
	if n == 0 || int64(buf.Len()) != n {
		t.Fatalf("wrote %d bytes, buffer has %d", n, buf.Len())
	}

	// Nothing left in the data dir but the db and its own sidecars.
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		switch e.Name() {
		case "push.db", "push.db-wal", "push.db-shm":
		default:
			t.Fatalf("snapshot left %s behind", e.Name())
		}
	}

	out := filepath.Join(t.TempDir(), "seed.db")
	if err := os.WriteFile(out, buf.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	seed, err := sql.Open("sqlite", "file:"+out+"?mode=ro")
	if err != nil {
		t.Fatal(err)
	}
	defer seed.Close()
	var count int
	if err := seed.QueryRow("SELECT COUNT(*) FROM tokens").Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 50 {
		t.Fatalf("snapshot has %d rows, want 50", count)
	}
}

func TestSnapshotServiceDBMissing(t *testing.T) {
	if _, err := snapshotServiceDB(filepath.Join(t.TempDir(), "nope.db"), &bytes.Buffer{}); err == nil {
		t.Fatal("a missing database must be an error, not an empty snapshot")
	}
}

func TestServiceSnapshotNamesClosed(t *testing.T) {
	for _, n := range []string{"registry", "links", "../etc/passwd", "test.luan.chat", "tunnel-claims"} {
		if _, ok := serviceSnapshotDBs[n]; ok {
			t.Errorf("%q must not be snapshottable", n)
		}
	}
	for _, n := range []string{"push", "connect", "home", "cloud", "fetch"} {
		if serviceSnapshotDBs[n] != n+".db" {
			t.Errorf("%q should snapshot %s.db, got %q", n, n, serviceSnapshotDBs[n])
		}
	}
	// The gateway's database has always been tunnel-claims.db on the box.
	if serviceSnapshotDBs["tunnel"] != "tunnel-claims.db" {
		t.Errorf("tunnel should snapshot tunnel-claims.db, got %q", serviceSnapshotDBs["tunnel"])
	}
}

func TestServiceEnvExport(t *testing.T) {
	dir := t.TempDir()
	body := "# push relay\nLCHAT_ADMIN_TOKEN=s3cret\n\nLCHAT_APNS_KEY_ID = abc\n"
	if err := os.WriteFile(filepath.Join(dir, "push.env"), []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := serviceEnvExport(dir, "push", false, &out); err != nil || out.String() != body {
		t.Fatalf("verbatim export: %q, %v", out.String(), err)
	}
	out.Reset()
	if err := serviceEnvExport(dir, "push", true, &out); err != nil {
		t.Fatal(err)
	}
	if got := out.String(); got != "LCHAT_ADMIN_TOKEN\nLCHAT_APNS_KEY_ID\n" || strings.Contains(got, "s3cret") {
		t.Fatalf("--names output: %q", got)
	}
}

func TestServiceEnvExportRefusals(t *testing.T) {
	dir := t.TempDir()
	for _, n := range []string{"registry", "links", "../etc/passwd", "test.luan.chat", ""} {
		if err := serviceEnvExport(dir, n, false, &bytes.Buffer{}); err == nil {
			t.Errorf("%q must be refused", n)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "links.env"), []byte("A=1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := serviceEnvExport(dir, "links", false, &bytes.Buffer{}); err != nil {
		t.Errorf("links has an env file and must be allowed: %v", err)
	}
	if err := serviceEnvExport(dir, "home", false, &bytes.Buffer{}); err == nil {
		t.Error("a missing env file must be an error")
	}
}
