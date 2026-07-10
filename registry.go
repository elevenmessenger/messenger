package main

import (
	"database/sql"
	"strings"
	"time"
)

// Registry is the router's control DB — the set of hosts it serves and how to
// reach each. It's deliberately separate from an instance's own SQLite: it holds
// routing + operator config, never message data. See docs/instance-router.md.
type Registry struct{ sql *sql.DB }

// Route is one host the router fronts: a messenger instance it lifecycle-manages
// (kind "instance") or a sibling service it only proxies (kind "service", e.g.
// the home server or push relay). The instance-only fields hold per-instance
// config that used to live in process env.
type Route struct {
	Host           string
	Kind           string
	Socket         string
	Status         string
	LastError      string
	DBPath         string
	Version        string
	PrevVersion    string
	AppStoreURL    string
	HomeOrigin     string
	PushRelayURL   string
	PushRelayToken string
	// HomeRegion + Provider are the geo and co-op seams (#550 Parts 7 + 10):
	// where a space lives and who runs it. Schema-only today — "" means the
	// single implicit region/provider (this box), and nothing keys behavior on
	// them yet; register() just records what a caller sets.
	HomeRegion string
	Provider   string
	CreatedAt  int64
}

func openRegistry(path string) (*Registry, error) {
	d, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	// One writer at a time keeps WAL happy (mirrors openDB).
	d.SetMaxOpenConns(1)
	for _, p := range []string{
		"PRAGMA journal_mode=WAL",
		"PRAGMA busy_timeout=5000",
		"PRAGMA synchronous=NORMAL",
	} {
		if _, err := d.Exec(p); err != nil {
			return nil, err
		}
	}
	r := &Registry{sql: d}
	if err := r.migrate(); err != nil {
		return nil, err
	}
	return r, nil
}

// migrate is additive (CREATE TABLE IF NOT EXISTS), like the instance schema, so
// deploying new code over an existing registry is safe.
func (r *Registry) migrate() error {
	if _, err := r.sql.Exec(`
CREATE TABLE IF NOT EXISTS routes (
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
  created_at       INTEGER NOT NULL
);`); err != nil {
		return err
	}
	// Additive column migrations for registries created before a column existed —
	// CREATE TABLE IF NOT EXISTS won't add columns to an existing table. Ignore the
	// "duplicate column" error so this stays idempotent.
	for _, stmt := range []string{
		`ALTER TABLE routes ADD COLUMN prev_version TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE routes ADD COLUMN home_region TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE routes ADD COLUMN provider TEXT NOT NULL DEFAULT ''`,
	} {
		if _, err := r.sql.Exec(stmt); err != nil && !strings.Contains(err.Error(), "duplicate column") {
			return err
		}
	}
	return nil
}

// list returns every route, ordered by host.
func (r *Registry) list() ([]Route, error) {
	rows, err := r.sql.Query(`
SELECT host, kind, socket, status, last_error, db_path, version, prev_version,
       app_store_url, home_origin, push_relay_url, push_relay_token,
       home_region, provider, created_at
FROM routes ORDER BY host`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Route
	for rows.Next() {
		var t Route
		if err := rows.Scan(&t.Host, &t.Kind, &t.Socket, &t.Status, &t.LastError,
			&t.DBPath, &t.Version, &t.PrevVersion, &t.AppStoreURL, &t.HomeOrigin,
			&t.PushRelayURL, &t.PushRelayToken, &t.HomeRegion, &t.Provider, &t.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

// get returns the route for host, or (nil, nil) if there is none.
func (r *Registry) get(host string) (*Route, error) {
	var t Route
	err := r.sql.QueryRow(`
SELECT host, kind, socket, status, last_error, db_path, version, prev_version,
       app_store_url, home_origin, push_relay_url, push_relay_token,
       home_region, provider, created_at
FROM routes WHERE host = ?`, host).Scan(&t.Host, &t.Kind, &t.Socket, &t.Status,
		&t.LastError, &t.DBPath, &t.Version, &t.PrevVersion, &t.AppStoreURL, &t.HomeOrigin,
		&t.PushRelayURL, &t.PushRelayToken, &t.HomeRegion, &t.Provider, &t.CreatedAt)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &t, nil
}

// delete removes a route by host (data-safe: it stops routing the host but never
// touches its DB or env file).
func (r *Registry) delete(host string) error {
	_, err := r.sql.Exec(`DELETE FROM routes WHERE host = ?`, host)
	return err
}

// upsert inserts or updates a route by host. (add-instance / register will drive
// this in a later step; it's here now so the router and its tests can seed
// routes.)
func (r *Registry) upsert(t Route) error {
	if t.CreatedAt == 0 {
		t.CreatedAt = time.Now().Unix()
	}
	if t.Status == "" {
		t.Status = "ready"
	}
	if t.Kind == "" {
		t.Kind = "instance"
	}
	_, err := r.sql.Exec(`
INSERT INTO routes (host, kind, socket, status, last_error, db_path, version, prev_version,
                    app_store_url, home_origin, push_relay_url, push_relay_token,
                    home_region, provider, created_at)
VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(host) DO UPDATE SET
  kind=excluded.kind, socket=excluded.socket, status=excluded.status,
  last_error=excluded.last_error, db_path=excluded.db_path, version=excluded.version,
  prev_version=excluded.prev_version,
  app_store_url=excluded.app_store_url, home_origin=excluded.home_origin,
  push_relay_url=excluded.push_relay_url, push_relay_token=excluded.push_relay_token,
  home_region=excluded.home_region, provider=excluded.provider`,
		t.Host, t.Kind, t.Socket, t.Status, t.LastError, t.DBPath, t.Version, t.PrevVersion,
		t.AppStoreURL, t.HomeOrigin, t.PushRelayURL, t.PushRelayToken,
		t.HomeRegion, t.Provider, t.CreatedAt)
	return err
}
