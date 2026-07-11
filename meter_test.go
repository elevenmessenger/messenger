package main

import (
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestStorageBytesForDB(t *testing.T) {
	dir := t.TempDir()
	db := filepath.Join(dir, "space.11ch.at.db")
	write := func(path string, n int) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, make([]byte, n), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(db, 1000)
	write(db+"-wal", 200)
	write(filepath.Join(dir, "space.11ch.at-blobs", "aa"), 5000)
	write(filepath.Join(dir, "space.11ch.at-blobs", "nested", "bb"), 300)
	// A sibling instance's files must not leak into the count.
	write(filepath.Join(dir, "other.11ch.at.db"), 9999)

	if got := storageBytesForDB(db); got != 6500 {
		t.Errorf("storageBytesForDB = %d, want 6500 (db+wal+blobs)", got)
	}
	// Missing everything → 0, no error.
	if got := storageBytesForDB(filepath.Join(dir, "absent.db")); got != 0 {
		t.Errorf("absent instance = %d, want 0", got)
	}
}

func TestMeterOnceRecordsReadings(t *testing.T) {
	db := openTestCloudDB(t)
	idA := insertSpaceRow(t, db, "a.11ch.at", 1000)
	idB := insertSpaceRow(t, db, "b.11ch.at", 1000)
	// A pending create (NULL host) is never swept.
	if _, err := db.sql.Exec(`INSERT INTO spaces(host, caller_id, requester, created_at) VALUES(NULL,'c','r',1)`); err != nil {
		t.Fatal(err)
	}

	bytesByHost := map[string]int64{"a.11ch.at": 12345, "b.11ch.at": 0}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /instances/{host}/stats", func(w http.ResponseWriter, r *http.Request) {
		h := r.PathValue("host")
		if h == "b.11ch.at" {
			w.WriteHeader(http.StatusInternalServerError) // stats down for b
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"storage_bytes": bytesByHost[h]})
	})
	sock := fakeControl(t, mux.ServeHTTP)
	s := &cloudServer{db: db, control: controlClient(sock), controlToken: "t"}

	if metered := s.meterOnce(); metered != 1 {
		t.Fatalf("metered = %d, want 1 (a recorded, b skipped)", metered)
	}
	spaces, err := db.listSpaces("c", "r")
	if err != nil {
		t.Fatal(err)
	}
	byHost := map[string]Space{}
	for _, sp := range spaces {
		byHost[sp.Host] = sp
	}
	if got := byHost["a.11ch.at"]; got.StorageBytes != 12345 || got.MeteredAt == 0 {
		t.Errorf("a = %+v, want 12345 bytes with a timestamp", got)
	}
	if got := byHost["b.11ch.at"]; got.StorageBytes != 0 || got.MeteredAt != 0 {
		t.Errorf("b = %+v, want untouched (stats error is a skip)", got)
	}
	_ = idA
	_ = idB

	// A later sweep refreshes the reading, never accumulates.
	bytesByHost["a.11ch.at"] = 200
	before := time.Now().Unix()
	s.meterOnce()
	spaces, _ = db.listSpaces("c", "r")
	for _, sp := range spaces {
		if sp.Host == "a.11ch.at" && (sp.StorageBytes != 200 || sp.MeteredAt < before) {
			t.Errorf("refresh: %+v, want 200 bytes, fresh timestamp", sp)
		}
	}
}
