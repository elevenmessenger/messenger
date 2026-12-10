package fleet

// Per-seat tiers (docs/tier-economics.md § Per-seat): checkout charges the
// live head count, webhooks mirror the billed seats into the ledger, storage
// caps scale per seat, the pool nets per seat, and the meter sweep trues the
// subscription quantity up in the runway before each renewal.

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/controlapi"
	"lchat/internal/envfile"
	"lchat/internal/registry"
	"lchat/internal/tokens"
)

func TestInstanceStatusPeople(t *testing.T) {
	dir := t.TempDir()
	prev := instanceDataDir
	instanceDataDir = dir
	defer func() { instanceDataDir = prev }()

	// Two people + one bot: members counts all three, people excludes the bot.
	db, err := openTestInstanceDB(filepath.Join(dir, "bots.11ch.at.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.sql.Close()
	if _, err := db.sql.Exec(`INSERT INTO users(id, created_at, is_agent) VALUES('admin',1,0),('pal',1,0),('eleven',1,1)`); err != nil {
		t.Fatal(err)
	}
	if m, p, _, _, err := instanceStatus("bots.11ch.at"); err != nil || m != 3 || p != 2 {
		t.Errorf("instanceStatus = (members %d, people %d, %v); want (3, 2, nil)", m, p, err)
	}

	// A DB from before is_agent existed: people falls back to the full count
	// rather than failing the stats read.
	legacyPath := filepath.Join(dir, "legacy.11ch.at.db")
	legacy, err := sql.Open("sqlite", legacyPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := legacy.Exec(`
CREATE TABLE users (id TEXT PRIMARY KEY, created_at INTEGER);
CREATE TABLE config (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE messages (id TEXT PRIMARY KEY);
CREATE TABLE threads (id TEXT PRIMARY KEY);
INSERT INTO users(id, created_at) VALUES('admin',1),('pal',1);`); err != nil {
		t.Fatal(err)
	}
	legacy.Close()
	if m, p, _, _, err := instanceStatus("legacy.11ch.at"); err != nil || m != 2 || p != 2 {
		t.Errorf("legacy instanceStatus = (members %d, people %d, %v); want (2, 2, nil)", m, p, err)
	}
}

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

func TestSetInstanceQuota(t *testing.T) {
	path := filepath.Join(t.TempDir(), "space.env")
	if err := os.WriteFile(path, []byte("LCHAT_ADMIN_TOKEN=secret\nLCHAT_DB=/data/x.db\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := setInstanceQuota(path, 25e9, "free"); err != nil {
		t.Fatal(err)
	}
	env, err := envfile.Read(path)
	if err != nil {
		t.Fatal(err)
	}
	// The cap and entitlement are set and every other var survived.
	if env["LCHAT_BLOB_QUOTA_BYTES"] != "25000000000" || env["LCHAT_ENTITLEMENT"] != "free" ||
		env["LCHAT_ADMIN_TOKEN"] != "secret" || env["LCHAT_DB"] != "/data/x.db" {
		t.Fatalf("env after set = %v", env)
	}
	// Idempotent update; an empty entitlement leaves the flag alone.
	if err := setInstanceQuota(path, 10e9, ""); err != nil {
		t.Fatal(err)
	}
	env, _ = envfile.Read(path)
	if env["LCHAT_BLOB_QUOTA_BYTES"] != "10000000000" || env["LCHAT_ENTITLEMENT"] != "free" {
		t.Fatalf("env after update = %v", env)
	}
	// A billing flip rides the same write; removal at 0 spares the flag.
	if err := setInstanceQuota(path, 0, "paid"); err != nil {
		t.Fatal(err)
	}
	env, _ = envfile.Read(path)
	if _, ok := env["LCHAT_BLOB_QUOTA_BYTES"]; ok {
		t.Fatalf("cap not removed: %v", env)
	}
	if env["LCHAT_ENTITLEMENT"] != "paid" {
		t.Fatalf("entitlement not flipped: %v", env)
	}
	// A missing instance surfaces not-exist (the handler's 404).
	if err := setInstanceQuota(filepath.Join(t.TempDir(), "absent.env"), 1, ""); !os.IsNotExist(err) {
		t.Errorf("absent env: err = %v, want not-exist", err)
	}
}

// The quota and meter pushes write DIFFERENT keys to the SAME env file from
// separate request goroutines; updateInstanceEnv serializes them so neither
// side's read-before-write snapshot can drop the other's keys. Hammered
// concurrently, every key family must survive.
func TestInstanceEnvWritesSerialized(t *testing.T) {
	envPath := filepath.Join(t.TempDir(), "space.env")
	if err := envfile.Write(envPath, map[string]string{"LCHAT_ADMIN_TOKEN": "keepme"}); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := 0; i < 50; i++ {
		wg.Add(2)
		go func() {
			defer wg.Done()
			if err := setInstanceQuota(envPath, 12345, "free"); err != nil {
				t.Error(err)
			}
		}()
		go func() {
			defer wg.Done()
			if err := setInstanceMeter(envPath, "https://cloud.example/api/usage", "tok"); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	env, err := envfile.Read(envPath)
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"LCHAT_ADMIN_TOKEN", "LCHAT_BLOB_QUOTA_BYTES", "LCHAT_METER_URL", "LCHAT_METER_TOKEN"} {
		if env[key] == "" {
			t.Errorf("%s lost in concurrent pushes: %v", key, env)
		}
	}
}

func TestTrashDirTime(t *testing.T) {
	// The "<host>-<unix>" suffix wins when present.
	got := trashDirTime("cnz.11ch.at-1700000000", nil)
	if want := time.Unix(1700000000, 0); !got.Equal(want) {
		t.Errorf("suffix parse = %v, want %v", got, want)
	}
	// No parseable suffix → mtime fallback (a zero time when info is nil).
	if !trashDirTime("weird-name-no-unix-xyz", nil).IsZero() {
		t.Error("unparseable name with nil info should be zero time")
	}
}

func TestPurgeTrash(t *testing.T) {
	dir := t.TempDir()
	now := time.Unix(1_800_000_000, 0)
	mk := func(name string) { //nolint
		if err := os.Mkdir(filepath.Join(dir, name), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	old := now.Add(-40 * 24 * time.Hour).Unix()
	fresh := now.Add(-2 * 24 * time.Hour).Unix()
	mk("old.11ch.at-" + strconv.FormatInt(old, 10))     // 40 days → purged
	mk("fresh.11ch.at-" + strconv.FormatInt(fresh, 10)) // 2 days → kept
	// a stray file (not a dir) must be ignored
	if err := os.WriteFile(filepath.Join(dir, "note.txt"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}

	removed, err := purgeTrash(dir, 30*24*time.Hour, now)
	if err != nil {
		t.Fatal(err)
	}
	if removed != 1 {
		t.Errorf("removed = %d, want 1", removed)
	}
	if _, err := os.Stat(filepath.Join(dir, "old.11ch.at-"+strconv.FormatInt(old, 10))); !os.IsNotExist(err) {
		t.Error("old trash should be gone")
	}
	if _, err := os.Stat(filepath.Join(dir, "fresh.11ch.at-"+strconv.FormatInt(fresh, 10))); err != nil {
		t.Error("fresh trash should remain")
	}

	// A missing trash dir is fine (nothing to purge).
	if n, err := purgeTrash(filepath.Join(dir, "does-not-exist"), time.Hour, now); err != nil || n != 0 {
		t.Errorf("missing dir: n=%d err=%v", n, err)
	}
}

// ---- instanceStatus + the controld stats endpoint -----------------------------

func TestInstanceStatusAndStatsHandler(t *testing.T) {
	dir := t.TempDir()
	prev := instanceDataDir
	instanceDataDir = dir
	defer func() { instanceDataDir = prev }()

	// A set-up space: the pre-seeded admin + setup_complete='1'.
	used, err := openTestInstanceDB(filepath.Join(dir, "used.11ch.at.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer used.sql.Close()
	if _, err := used.sql.Exec(`INSERT INTO users(id, created_at) VALUES('admin',1)`); err != nil {
		t.Fatal(err)
	}
	if err := used.setSetupComplete(true); err != nil {
		t.Fatal(err)
	}
	// A never-set-up space: the pre-seeded admin, no setup_complete row.
	fresh, err := openTestInstanceDB(filepath.Join(dir, "fresh.11ch.at.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer fresh.sql.Close()
	if _, err := fresh.sql.Exec(`INSERT INTO users(id, created_at) VALUES('admin',1)`); err != nil {
		t.Fatal(err)
	}
	// A never-set-up space that nonetheless HAS content (a stray thread) — the
	// content guard must protect it even though setup_complete is unset.
	withMsg, err := openTestInstanceDB(filepath.Join(dir, "hascontent.11ch.at.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer withMsg.sql.Close()
	if _, err := withMsg.sql.Exec(`INSERT INTO users(id, created_at) VALUES('admin',1)`); err != nil {
		t.Fatal(err)
	}
	if _, err := withMsg.sql.Exec(`INSERT INTO threads(id, kind, created_at) VALUES('t1','group',1)`); err != nil {
		t.Fatal(err)
	}

	if m, _, sc, hc, err := instanceStatus("used.11ch.at"); err != nil || m != 1 || !sc || hc {
		t.Errorf("instanceStatus(used) = (%d, %v, %v, %v); want (1, true, false, nil)", m, sc, hc, err)
	}
	if m, _, sc, hc, err := instanceStatus("fresh.11ch.at"); err != nil || m != 1 || sc || hc {
		t.Errorf("instanceStatus(fresh) = (%d, %v, %v, %v); want (1, false, false, nil)", m, sc, hc, err)
	}
	if m, _, sc, hc, err := instanceStatus("hascontent.11ch.at"); err != nil || m != 1 || sc || !hc {
		t.Errorf("instanceStatus(hascontent) = (%d, %v, %v, %v); want (1, false, true, nil)", m, sc, hc, err)
	}
	if _, _, _, _, err := instanceStatus("missing.11ch.at"); !os.IsNotExist(err) {
		t.Errorf("missing instance should be not-exist, got %v", err)
	}

	// The stats endpoint, routed + auth-gated, reports the signals.
	c := &controld{tokenHash: tokens.Hash("secret")}
	srv := httptest.NewServer(c.handler())
	defer srv.Close()
	req, _ := http.NewRequest("GET", srv.URL+"/instances/fresh.11ch.at/stats", nil)
	req.Header.Set("Authorization", "Bearer secret")
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("stats HTTP %d", resp.StatusCode)
	}
	var body struct {
		Members       int  `json:"members"`
		SetupComplete bool `json:"setup_complete"`
		HasContent    bool `json:"has_content"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&body)
	if body.Members != 1 || body.SetupComplete || body.HasContent {
		t.Errorf("stats = %+v, want members 1, setup_complete false, has_content false", body)
	}

	// No token → 401.
	req2, _ := http.NewRequest("GET", srv.URL+"/instances/fresh.11ch.at/stats", nil)
	resp2, _ := srv.Client().Do(req2)
	if resp2.StatusCode != 401 {
		t.Errorf("unauth stats = %d, want 401", resp2.StatusCode)
	}
	resp2.Body.Close()
}

// ---- reaping a hibernating space -----------------------------------------------

// A hibernate-created space that never woke (route + env, no DB, no unit, no
// process) must be reapable through the control daemon exactly as the cloud's
// reaper drives it: its stats answer definitionally from the registry (never
// set up, no content), and the delete must not depend on a systemd unit
// existing. (The reaper's own decision is covered by internal/cloud's
// reapOnce tests.)
func TestControldReapsNeverWokenHibernatingSpace(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "dead.11ch.at"

	// Systemd stand-in: stopping the (nonexistent) instance unit FAILS, as a
	// systemd that errors on unknown units would — the hibernating delete path
	// must shrug (best-effort), not abort the reap.
	var calls []string
	systemctl = func(args ...string) error {
		call := strings.Join(args, " ")
		calls = append(calls, call)
		if call == "disable --now lchat@"+host {
			return fmt.Errorf("unit lchat@%s not loaded", host)
		}
		return nil
	}

	// The register-only footprint a hibernate-create leaves when its first wake
	// never happened: a routed row + env file. No DB, no unit, no process.
	if err := reg.Upsert(registry.Route{Host: host, Kind: "instance",
		Socket: filepath.Join(instanceSocketDir, host+".sock"), Status: "ready", Hibernate: true}); err != nil {
		t.Fatal(err)
	}
	if err := envfile.Write(filepath.Join(instanceDataDir, host+".env"), map[string]string{"LCHAT_ADMIN_TOKEN": "tok"}); err != nil {
		t.Fatal(err)
	}

	const token = "ctl"
	c := &controld{reg: reg, tokenHash: tokens.Hash(token), maxInstances: 40, minFreeGB: 5}
	srv := httptest.NewServer(c.handler())
	defer srv.Close()
	do := func(method, path string) *http.Response {
		req, _ := http.NewRequest(method, srv.URL+path, nil)
		req.Header.Set("Authorization", "Bearer "+token)
		resp, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { resp.Body.Close() })
		return resp
	}

	var st controlapi.Stats
	resp := do("GET", "/instances/"+host+"/stats")
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("stats: HTTP %d, %v", resp.StatusCode, err)
	}
	if st.SetupComplete || st.Members > 1 || st.HasContent {
		t.Fatalf("never-woken space must look unclaimed, got %+v", st)
	}
	if resp := do("DELETE", "/instances/"+host); resp.StatusCode != http.StatusOK {
		t.Fatalf("delete: HTTP %d (calls: %v)", resp.StatusCode, calls)
	}
	// Route gone, env archived (recoverable).
	if rt, _ := reg.Get(host); rt != nil {
		t.Errorf("route still present: %+v", rt)
	}
	matches, err := filepath.Glob(filepath.Join(instanceDataDir, "trash", host+"-*", host+".env"))
	if err != nil || len(matches) != 1 {
		t.Errorf("archived env not in trash (matches=%v err=%v)", matches, err)
	}
}
