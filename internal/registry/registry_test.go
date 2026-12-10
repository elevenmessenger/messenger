package registry

import (
	"database/sql"
	"path/filepath"
	"testing"
)

func TestRegistryGet(t *testing.T) {
	reg, err := Open(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	if got, err := reg.Get("missing.example.com"); err != nil || got != nil {
		t.Fatalf("get(missing) = %v, %v; want nil, nil", got, err)
	}
	if err := reg.Upsert(Route{Host: "chat.example.com", Kind: "instance", Socket: "/run/lchat/chat.example.com.sock", Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	got, err := reg.Get("chat.example.com")
	if err != nil || got == nil {
		t.Fatalf("get(existing) = %v, %v", got, err)
	}
	if got.Socket != "/run/lchat/chat.example.com.sock" || got.Status != "ready" || got.Kind != "instance" {
		t.Errorf("get returned %+v", *got)
	}

	// delete stops routing the host.
	if err := reg.Delete("chat.example.com"); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if got, err := reg.Get("chat.example.com"); err != nil || got != nil {
		t.Fatalf("after delete, get = %v, %v; want nil, nil", got, err)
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

	reg, err := Open(path)
	if err != nil {
		t.Fatalf("open over pre-seam registry: %v", err)
	}
	rt, err := reg.Get("old.example.com")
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
	if err := reg.Upsert(*rt); err != nil {
		t.Fatalf("upsert with placement: %v", err)
	}
	got, err := reg.Get("old.example.com")
	if err != nil || got == nil || got.HomeRegion != "us-east-1" || got.Provider != "aws" {
		t.Errorf("round-trip = %+v, %v", got, err)
	}

	// migrate is idempotent — reopening must not trip on the added columns.
	if _, err := Open(path); err != nil {
		t.Errorf("reopen after migration: %v", err)
	}
}

// The due-time index's registry half (internal/fleet/activator.go's actDueStore): setNextDue
// is a narrow write, dueInstances returns exactly the ready instances whose
// time has arrived, and a route rewrite (deploy's read-modify-write upsert)
// must not clobber a sleeping host's due time.
func TestRegistryDueTimeIndex(t *testing.T) {
	reg, err := Open(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	seed := []Route{
		{Host: "sleepy.example.com", Kind: "instance", Socket: "/run/a.sock", Hibernate: true},
		{Host: "quiet.example.com", Kind: "instance", Socket: "/run/b.sock", Hibernate: true},
		{Host: "svc.example.com", Kind: "service", Socket: "/run/c.sock"},
		{Host: "broken.example.com", Kind: "instance", Socket: "/run/d.sock", Status: "failed", Hibernate: true},
		{Host: "manual.example.com", Kind: "instance", Socket: "/run/e.sock"}, // systemd-managed (hibernate off)
	}
	for _, rt := range seed {
		if err := reg.Upsert(rt); err != nil {
			t.Fatalf("upsert %s: %v", rt.Host, err)
		}
	}
	const now = int64(1_700_000_000)
	for host, due := range map[string]int64{
		"sleepy.example.com": now - 5, // due
		"svc.example.com":    now - 5, // due but a service — never woken
		"broken.example.com": now - 5, // due but not ready — never woken
		"manual.example.com": now - 5, // due but NOT hibernating — always on, never due-woken
		// quiet: next_due stays 0 — nothing scheduled, never due-woken
	} {
		if err := reg.SetNextDue(host, due); err != nil {
			t.Fatalf("setNextDue %s: %v", host, err)
		}
	}

	due, err := reg.DueInstances(now)
	if err != nil {
		t.Fatalf("dueInstances: %v", err)
	}
	if len(due) != 1 || due[0].Host != "sleepy.example.com" {
		t.Fatalf("dueInstances = %+v, want just sleepy.example.com", due)
	}
	// Not yet due: a future timestamp stays out of the set.
	if err := reg.SetNextDue("sleepy.example.com", now+60); err != nil {
		t.Fatal(err)
	}
	if due, _ := reg.DueInstances(now); len(due) != 0 {
		t.Fatalf("future due time returned early: %+v", due)
	}

	// Read-modify-write (how deploy/rollback update a route) carries next_due.
	rt, err := reg.Get("sleepy.example.com")
	if err != nil || rt == nil {
		t.Fatalf("get: %+v, %v", rt, err)
	}
	rt.Version = "v2"
	if err := reg.Upsert(*rt); err != nil {
		t.Fatalf("upsert rewrite: %v", err)
	}
	if got, _ := reg.Get("sleepy.example.com"); got.NextDue != now+60 {
		t.Fatalf("route rewrite clobbered next_due: %d, want %d", got.NextDue, now+60)
	}

	// The narrow setters stay orthogonal: the rewrite above carried the
	// hibernate flag, and setHibernate must not touch next_due.
	if got, _ := reg.Get("sleepy.example.com"); !got.Hibernate {
		t.Fatal("route rewrite dropped the hibernate flag")
	}
	if err := reg.SetHibernate("sleepy.example.com", false); err != nil {
		t.Fatalf("setHibernate: %v", err)
	}
	if got, _ := reg.Get("sleepy.example.com"); got.Hibernate || got.NextDue != now+60 {
		t.Fatalf("setHibernate clobbered the route: hibernate=%v next_due=%d", got.Hibernate, got.NextDue)
	}

	// An unknown host is a quiet no-op — it can't be woken anyway.
	if err := reg.SetNextDue("ghost.example.com", now); err != nil {
		t.Fatalf("setNextDue unknown host: %v", err)
	}
}

// A registry created before the hibernate column existed must gain it on open,
// with existing rows reading as hibernate=off — the live fleet's registry is
// exactly such a DB, so the migration must default every real instance to the
// classic systemd shape (the whole point of the per-host opt-in).
func TestRegistryMigratesHibernateColumn(t *testing.T) {
	path := filepath.Join(t.TempDir(), "reg.db")

	// The schema as of the due-time index — everything current EXCEPT hibernate.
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
  home_region      TEXT NOT NULL DEFAULT '',
  provider         TEXT NOT NULL DEFAULT '',
  next_due         INTEGER NOT NULL DEFAULT 0,
  created_at       INTEGER NOT NULL
);
INSERT INTO routes (host, kind, socket, created_at) VALUES ('old.example.com', 'instance', '/run/lchat/old.sock', 1700000000);
`); err != nil {
		t.Fatal(err)
	}
	if err := old.Close(); err != nil {
		t.Fatal(err)
	}

	reg, err := Open(path)
	if err != nil {
		t.Fatalf("open over pre-hibernate registry: %v", err)
	}
	rt, err := reg.Get("old.example.com")
	if err != nil || rt == nil {
		t.Fatalf("get pre-existing row: %+v, %v", rt, err)
	}
	if rt.Hibernate {
		t.Error("pre-existing row: hibernate=true, want the systemd-managed default (false)")
	}

	// The flag round-trips through both the narrow setter and a full upsert.
	if err := reg.SetHibernate("old.example.com", true); err != nil {
		t.Fatalf("setHibernate: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || !got.Hibernate {
		t.Fatalf("after setHibernate, route = %+v, want hibernate on", got)
	}
	rt, _ = reg.Get("old.example.com")
	rt.Hibernate = false
	if err := reg.Upsert(*rt); err != nil {
		t.Fatalf("upsert with hibernate: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || got.Hibernate {
		t.Fatalf("after upsert, route = %+v, want hibernate off", got)
	}

	// migrate is idempotent — reopening must not trip on the added column.
	if _, err := Open(path); err != nil {
		t.Errorf("reopen after migration: %v", err)
	}
}

// A registry created before the replication column existed must gain it on
// open, with existing rows reading as "" — the stream class, i.e. exactly the
// pre-ladder behavior, so a deploy over the live fleet's registry changes no
// host's durability until an operator (or billing) says so.
func TestRegistryMigratesReplicationColumn(t *testing.T) {
	path := filepath.Join(t.TempDir(), "reg.db")

	// The schema as of the hibernate flag — everything current EXCEPT replication.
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
  home_region      TEXT NOT NULL DEFAULT '',
  provider         TEXT NOT NULL DEFAULT '',
  hibernate        INTEGER NOT NULL DEFAULT 0,
  next_due         INTEGER NOT NULL DEFAULT 0,
  created_at       INTEGER NOT NULL
);
INSERT INTO routes (host, kind, socket, hibernate, created_at) VALUES ('old.example.com', 'instance', '/run/lchat/old.sock', 1, 1700000000);
`); err != nil {
		t.Fatal(err)
	}
	if err := old.Close(); err != nil {
		t.Fatal(err)
	}

	reg, err := Open(path)
	if err != nil {
		t.Fatalf("open over pre-replication registry: %v", err)
	}
	rt, err := reg.Get("old.example.com")
	if err != nil || rt == nil {
		t.Fatalf("get pre-existing row: %+v, %v", rt, err)
	}
	if rt.Replication != "" {
		t.Errorf("pre-existing row: replication=%q, want \"\" (the stream default)", rt.Replication)
	}

	// The class round-trips through the narrow setter, an upsert carries it,
	// and setReplication stays orthogonal to the rest of the route.
	if err := reg.SetReplication("old.example.com", ReplicationDaily); err != nil {
		t.Fatalf("setReplication: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || got.Replication != ReplicationDaily || !got.Hibernate {
		t.Fatalf("after setReplication, route = %+v, want daily + hibernate intact", got)
	}
	rt, _ = reg.Get("old.example.com")
	rt.Version = "v2"
	if err := reg.Upsert(*rt); err != nil {
		t.Fatalf("upsert rewrite: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || got.Replication != ReplicationDaily {
		t.Fatalf("route rewrite dropped the class: %+v", got)
	}

	// Garbage never lands: no write path may store a class the wake path would
	// silently read as stream.
	if err := reg.SetReplication("old.example.com", "hourly"); err == nil {
		t.Error("setReplication accepted an unknown class")
	}
	if got, _ := reg.Get("old.example.com"); got == nil || got.Replication != ReplicationDaily {
		t.Fatalf("rejected set still changed the row: %+v", got)
	}

	// An unknown host is a quiet no-op, matching setHibernate/setNextDue.
	if err := reg.SetReplication("ghost.example.com", ReplicationBatched); err != nil {
		t.Fatalf("setReplication unknown host: %v", err)
	}

	// migrate is idempotent — reopening must not trip on the added column.
	if _, err := Open(path); err != nil {
		t.Errorf("reopen after migration: %v", err)
	}
}

func TestRegistryMigratesCanaryColumn(t *testing.T) {
	path := filepath.Join(t.TempDir(), "reg.db")

	// The schema as of the replication column — everything current EXCEPT canary.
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
  home_region      TEXT NOT NULL DEFAULT '',
  provider         TEXT NOT NULL DEFAULT '',
  hibernate        INTEGER NOT NULL DEFAULT 0,
  replication      TEXT NOT NULL DEFAULT '',
  next_due         INTEGER NOT NULL DEFAULT 0,
  created_at       INTEGER NOT NULL
);
INSERT INTO routes (host, kind, socket, hibernate, created_at) VALUES ('old.example.com', 'instance', '/run/lchat/old.sock', 1, 1700000000);
`); err != nil {
		t.Fatal(err)
	}
	if err := old.Close(); err != nil {
		t.Fatal(err)
	}

	reg, err := Open(path)
	if err != nil {
		t.Fatalf("open over pre-canary registry: %v", err)
	}
	// Existing rows read as canary=false — a live instance is never a throwaway
	// by default; the flag is only ever set deliberately.
	rt, err := reg.Get("old.example.com")
	if err != nil || rt == nil {
		t.Fatalf("get pre-existing row: %+v, %v", rt, err)
	}
	if rt.Canary {
		t.Error("pre-existing row: canary=true, want the never-inferred default (false)")
	}

	// The flag round-trips through the narrow setter, an upsert carries it, and
	// setCanary stays orthogonal to the rest of the route (hibernate intact).
	if err := reg.SetCanary("old.example.com", true); err != nil {
		t.Fatalf("setCanary: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || !got.Canary || !got.Hibernate {
		t.Fatalf("after setCanary, route = %+v, want canary + hibernate intact", got)
	}
	rt, _ = reg.Get("old.example.com")
	rt.Version = "v2"
	if err := reg.Upsert(*rt); err != nil {
		t.Fatalf("upsert rewrite: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || !got.Canary {
		t.Fatalf("route rewrite dropped the canary flag: %+v", got)
	}
	// Clearing it round-trips too, and an unknown host is a quiet no-op.
	if err := reg.SetCanary("old.example.com", false); err != nil {
		t.Fatalf("setCanary off: %v", err)
	}
	if got, _ := reg.Get("old.example.com"); got == nil || got.Canary {
		t.Fatalf("setCanary off left it flagged: %+v", got)
	}
	if err := reg.SetCanary("ghost.example.com", true); err != nil {
		t.Fatalf("setCanary unknown host should no-op: %v", err)
	}
}
