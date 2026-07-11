package main

import (
	"database/sql"
	"flag"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestFlagsAfterPositional(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	socket := fs.String("socket", "", "")
	all := fs.Bool("all", false, "")
	// host BEFORE the flags — the natural order that the stdlib parser drops.
	if err := fs.Parse(reorderFlagsFirst(fs, []string{"chat.example.com", "--socket", "/x.sock", "--all"})); err != nil {
		t.Fatalf("parse: %v", err)
	}
	if *socket != "/x.sock" {
		t.Errorf("socket = %q, want /x.sock", *socket)
	}
	if !*all {
		t.Error("all = false, want true")
	}
	if fs.Arg(0) != "chat.example.com" {
		t.Errorf("Arg(0) = %q, want chat.example.com", fs.Arg(0))
	}
}

func TestReorderDoesNotPullFlagAsValue(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	fs.String("socket", "", "")
	fs.String("router-unit", "", "")
	// --socket is given no value (next token is another flag); reorder must not
	// swallow --router-unit as --socket's value.
	out := reorderFlagsFirst(fs, []string{"host", "--socket", "--router-unit", "foo"})
	if !strings.Contains(strings.Join(out, " "), "--router-unit foo") {
		t.Errorf("reorder paired a flag as a value: %v", out)
	}
}

func TestValidHost(t *testing.T) {
	ok := []string{"chat.example.com", "rtr-test.example.com", "a.b", "x1.y2.example.com"}
	bad := []string{"", "nodots", "-bad.example.com", "bad-.example.com", "has space.com", "Chat.Example.com", "a/b.com", "a..b"}
	for _, h := range ok {
		if !validHost(h) {
			t.Errorf("validHost(%q) = false, want true", h)
		}
	}
	for _, h := range bad {
		if validHost(h) {
			t.Errorf("validHost(%q) = true, want false", h)
		}
	}
}

func TestCheckSocketLen(t *testing.T) {
	if err := checkSocketLen("/run/lchat/chat.example.com.sock"); err != nil {
		t.Errorf("short path: unexpected error %v", err)
	}
	long := "/run/lchat/" + strings.Repeat("a", 120) + ".sock"
	if err := checkSocketLen(long); err == nil {
		t.Error("long path: expected error, got nil")
	}
}

func TestEnvFileRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "chat.example.com.env")
	in := map[string]string{"LCHAT_ADMIN_TOKEN": "tok-123", "LCHAT_HOME_ORIGIN": "https://home.example.com"}
	if err := writeEnvFile(path, in); err != nil {
		t.Fatalf("write: %v", err)
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("perms = %v, want -rw-------", fi.Mode().Perm())
	}
	out, err := readEnvFile(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	for k, v := range in {
		if out[k] != v {
			t.Errorf("readEnvFile[%q] = %q, want %q", k, out[k], v)
		}
	}
}

func TestRegistryGet(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	if got, err := reg.get("missing.example.com"); err != nil || got != nil {
		t.Fatalf("get(missing) = %v, %v; want nil, nil", got, err)
	}
	if err := reg.upsert(Route{Host: "chat.example.com", Kind: "instance", Socket: "/run/lchat/chat.example.com.sock", Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	got, err := reg.get("chat.example.com")
	if err != nil || got == nil {
		t.Fatalf("get(existing) = %v, %v", got, err)
	}
	if got.Socket != "/run/lchat/chat.example.com.sock" || got.Status != "ready" || got.Kind != "instance" {
		t.Errorf("get returned %+v", *got)
	}

	// delete stops routing the host.
	if err := reg.delete("chat.example.com"); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if got, err := reg.get("chat.example.com"); err != nil || got != nil {
		t.Fatalf("after delete, get = %v, %v; want nil, nil", got, err)
	}
}

// The register/materialize seam must be pure refactor: running the two named
// steps by hand ends in exactly the state `lchat add-instance` produces.
func TestRegisterThenMaterializeMatchesAddInstance(t *testing.T) {
	reg := controlTestEnv(t)

	composed, err := addInstance(reg, addInstanceOpts{Host: "composed.example.com"})
	if err != nil {
		t.Fatalf("addInstance: %v", err)
	}

	route, token, err := registerInstance(reg, addInstanceOpts{Host: "split.example.com"})
	if err != nil {
		t.Fatalf("register: %v", err)
	}
	// After register alone the space exists but nothing runs: a "creating" row,
	// no env file (the token's only persistent home is written by materialize).
	if rt, err := reg.get("split.example.com"); err != nil || rt == nil || rt.Status != "creating" {
		t.Fatalf("after register, route = %+v, err %v; want status creating", rt, err)
	}
	if _, err := os.Stat(filepath.Join(instanceDataDir, "split.example.com.env")); !os.IsNotExist(err) {
		t.Error("register wrote the env file — that's materialize's job")
	}
	split, err := materializeInstance(reg, route, token, addInstanceOpts{Host: "split.example.com"})
	if err != nil {
		t.Fatalf("materialize: %v", err)
	}

	// Both paths yield a ready route with the same host-independent shape…
	for _, host := range []string{"composed.example.com", "split.example.com"} {
		res := composed
		if host == "split.example.com" {
			res = split
		}
		rt, err := reg.get(host)
		if err != nil || rt == nil {
			t.Fatalf("get(%s): %+v, %v", host, rt, err)
		}
		if rt.Status != "ready" || rt.Kind != "instance" || rt.Version == "" {
			t.Errorf("%s: route = %+v, want ready instance with a version", host, *rt)
		}
		// …an env file holding the admin token the result reports…
		env, err := readEnvFile(filepath.Join(instanceDataDir, host+".env"))
		if err != nil {
			t.Fatalf("read env %s: %v", host, err)
		}
		if env["LCHAT_ADMIN_TOKEN"] != res.AdminToken {
			t.Errorf("%s: env token != result token", host)
		}
		// …and a setup link minted against the started instance.
		if !strings.HasPrefix(res.SetupLink, "https://"+host+"/join/setup#") {
			t.Errorf("%s: setup link = %q", host, res.SetupLink)
		}
	}

	// Field-for-field, the two routes differ only in what derives from the host
	// (paths, sockets) and the create timestamp.
	a, _ := reg.get("composed.example.com")
	b, _ := reg.get("split.example.com")
	for _, rt := range []*Route{a, b} {
		rt.Host, rt.Socket, rt.DBPath, rt.CreatedAt = "", "", "", 0
	}
	if !reflect.DeepEqual(*a, *b) {
		t.Errorf("routes diverge:\n composed %+v\n split    %+v", *a, *b)
	}
}

// register() carries the geo/co-op placement seams onto the row, and
// materialize preserves them through its ready upsert. Nothing else may key on
// them yet — this test pins only the plumbing.
func TestRegisterAcceptsRegionProvider(t *testing.T) {
	reg := controlTestEnv(t)

	opts := addInstanceOpts{Host: "geo.example.com", HomeRegion: "eu-central-1", Provider: "hetzner"}
	route, token, err := registerInstance(reg, opts)
	if err != nil {
		t.Fatalf("register: %v", err)
	}
	if rt, _ := reg.get("geo.example.com"); rt == nil || rt.HomeRegion != "eu-central-1" || rt.Provider != "hetzner" {
		t.Fatalf("after register, route = %+v, want home_region/provider recorded", rt)
	}
	if _, err := materializeInstance(reg, route, token, opts); err != nil {
		t.Fatalf("materialize: %v", err)
	}
	rt, _ := reg.get("geo.example.com")
	if rt == nil || rt.Status != "ready" || rt.HomeRegion != "eu-central-1" || rt.Provider != "hetzner" {
		t.Errorf("after materialize, route = %+v, want placement preserved on the ready row", rt)
	}
}

// A registry created before the geo/co-op columns existed must gain them on
// open, with existing rows reading as the implicit ""/"" placement — live boxes
// carry such DBs, so the migration has to be safe over real data.
func TestRegistryMigratesGeoProviderColumns(t *testing.T) {
	path := filepath.Join(t.TempDir(), "reg.db")

	// Build the pre-seam schema by hand and seed a row, as a live box would have.
	old, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := old.Exec(`
CREATE TABLE routes (
  host             TEXT PRIMARY KEY,
  kind             TEXT NOT NULL,
  socket           TEXT NOT NULL,
  status           TEXT NOT NULL DEFAULT 'ready',
  last_error       TEXT NOT NULL DEFAULT '',
  db_path          TEXT NOT NULL DEFAULT '',
  version          TEXT NOT NULL DEFAULT '',
  prev_version     TEXT NOT NULL DEFAULT '',
  app_store_url    TEXT NOT NULL DEFAULT '',
  home_origin      TEXT NOT NULL DEFAULT '',
  push_relay_url   TEXT NOT NULL DEFAULT '',
  push_relay_token TEXT NOT NULL DEFAULT '',
  created_at       INTEGER NOT NULL
);
INSERT INTO routes (host, kind, socket, created_at) VALUES ('old.example.com', 'instance', '/run/lchat/old.sock', 1700000000);
`); err != nil {
		t.Fatal(err)
	}
	if err := old.Close(); err != nil {
		t.Fatal(err)
	}

	reg, err := openRegistry(path)
	if err != nil {
		t.Fatalf("open over pre-seam registry: %v", err)
	}
	rt, err := reg.get("old.example.com")
	if err != nil || rt == nil {
		t.Fatalf("get pre-existing row: %+v, %v", rt, err)
	}
	if rt.HomeRegion != "" || rt.Provider != "" {
		t.Errorf("pre-existing row: home_region=%q provider=%q, want the implicit \"\"/\"\"", rt.HomeRegion, rt.Provider)
	}
	// The pre-seam schema predates next_due too — the same open must add it.
	if rt.NextDue != 0 {
		t.Errorf("pre-existing row: next_due=%d, want 0", rt.NextDue)
	}

	// New values round-trip through the migrated table.
	rt.HomeRegion, rt.Provider = "us-east-1", "aws"
	if err := reg.upsert(*rt); err != nil {
		t.Fatalf("upsert with placement: %v", err)
	}
	got, err := reg.get("old.example.com")
	if err != nil || got == nil || got.HomeRegion != "us-east-1" || got.Provider != "aws" {
		t.Errorf("round-trip = %+v, %v", got, err)
	}

	// migrate is idempotent — reopening must not trip on the added columns.
	if _, err := openRegistry(path); err != nil {
		t.Errorf("reopen after migration: %v", err)
	}
}

// The due-time index's registry half (activator.go's actDueStore): setNextDue
// is a narrow write, dueInstances returns exactly the ready instances whose
// time has arrived, and a route rewrite (deploy's read-modify-write upsert)
// must not clobber a sleeping host's due time.
func TestRegistryDueTimeIndex(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	seed := []Route{
		{Host: "sleepy.example.com", Kind: "instance", Socket: "/run/a.sock"},
		{Host: "quiet.example.com", Kind: "instance", Socket: "/run/b.sock"},
		{Host: "svc.example.com", Kind: "service", Socket: "/run/c.sock"},
		{Host: "broken.example.com", Kind: "instance", Socket: "/run/d.sock", Status: "failed"},
	}
	for _, rt := range seed {
		if err := reg.upsert(rt); err != nil {
			t.Fatalf("upsert %s: %v", rt.Host, err)
		}
	}
	const now = int64(1_700_000_000)
	for host, due := range map[string]int64{
		"sleepy.example.com": now - 5, // due
		"svc.example.com":    now - 5, // due but a service — never woken
		"broken.example.com": now - 5, // due but not ready — never woken
		// quiet: next_due stays 0 — nothing scheduled, never due-woken
	} {
		if err := reg.setNextDue(host, due); err != nil {
			t.Fatalf("setNextDue %s: %v", host, err)
		}
	}

	due, err := reg.dueInstances(now)
	if err != nil {
		t.Fatalf("dueInstances: %v", err)
	}
	if len(due) != 1 || due[0].Host != "sleepy.example.com" {
		t.Fatalf("dueInstances = %+v, want just sleepy.example.com", due)
	}
	// Not yet due: a future timestamp stays out of the set.
	if err := reg.setNextDue("sleepy.example.com", now+60); err != nil {
		t.Fatal(err)
	}
	if due, _ := reg.dueInstances(now); len(due) != 0 {
		t.Fatalf("future due time returned early: %+v", due)
	}

	// Read-modify-write (how deploy/rollback update a route) carries next_due.
	rt, err := reg.get("sleepy.example.com")
	if err != nil || rt == nil {
		t.Fatalf("get: %+v, %v", rt, err)
	}
	rt.Version = "v2"
	if err := reg.upsert(*rt); err != nil {
		t.Fatalf("upsert rewrite: %v", err)
	}
	if got, _ := reg.get("sleepy.example.com"); got.NextDue != now+60 {
		t.Fatalf("route rewrite clobbered next_due: %d, want %d", got.NextDue, now+60)
	}

	// An unknown host is a quiet no-op — it can't be woken anyway.
	if err := reg.setNextDue("ghost.example.com", now); err != nil {
		t.Fatalf("setNextDue unknown host: %v", err)
	}
}
