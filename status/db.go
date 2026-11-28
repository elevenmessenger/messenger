package main

// 🤖 The status app's one SQLite database. Everything it learns lands here:
// probe results, the problems worked out from them, the frozen archive of
// the old status site, and the ledgers rebuilt from that archive plus the
// committed files. Migrations are additive CREATE ... IF NOT EXISTS, the same
// rule as every other Eleven service, so a new build over an old database is
// always safe.
//
// Two kinds of table:
//   - kept: probes, archive, usage, hardening, kv. Written by jobs; a lost
//     row is lost history.
//   - derived: incidents, access_rows, prompt_sessions, prompts,
//     carbon_built. Rebuilt in full, in one transaction, from the kept
//     tables and the embedded files. Never edit them by hand.

import (
	"database/sql"
	"time"

	_ "modernc.org/sqlite"
)

type DB struct{ sql *sql.DB }

const schema = `
CREATE TABLE IF NOT EXISTS probes (
  service TEXT NOT NULL,
  ts      INTEGER NOT NULL,          -- unix seconds
  state   TEXT NOT NULL,             -- ok | slow | down
  ms      INTEGER NOT NULL,          -- response time; the timeout when down
  build   TEXT NOT NULL DEFAULT '',  -- what the process reported
  detail  TEXT NOT NULL DEFAULT '',  -- why a check failed, in words
  PRIMARY KEY (service, ts)
);
CREATE INDEX IF NOT EXISTS probes_ts ON probes(ts);

CREATE TABLE IF NOT EXISTS incidents (
  id       TEXT PRIMARY KEY,         -- service + start, stable across rebuilds
  service  TEXT NOT NULL,
  started  INTEGER NOT NULL,
  ended    INTEGER NOT NULL DEFAULT 0, -- 0 = still going
  worst    TEXT NOT NULL,            -- slow | down
  peak_ms  INTEGER NOT NULL DEFAULT 0,
  timeline TEXT NOT NULL DEFAULT '[]' -- JSON [{ts, text}], check-derived
);
CREATE INDEX IF NOT EXISTS incidents_started ON incidents(started);

CREATE TABLE IF NOT EXISTS archive (
  path    TEXT PRIMARY KEY,          -- the old site's path, no leading slash
  ctype   TEXT NOT NULL,
  gz      BLOB NOT NULL,             -- gzip of the bytes as published
  sha256  TEXT NOT NULL,             -- of the uncompressed bytes
  bytes   INTEGER NOT NULL,
  fetched INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS access_rows (
  id       TEXT PRIMARY KEY,
  ts       INTEGER NOT NULL,
  end_ts   INTEGER NOT NULL,
  actor    TEXT NOT NULL,
  kind     TEXT NOT NULL,            -- release | settings | shell | run
  action   TEXT NOT NULL,            -- plain words: "Shell session on ..."
  target   TEXT NOT NULL DEFAULT '', -- a service name, or "a space"
  via      TEXT NOT NULL DEFAULT '', -- admin-tunnel | public | console | cli | ''
  keys     TEXT NOT NULL DEFAULT '', -- setting names only, comma-separated
  why      TEXT NOT NULL DEFAULT '', -- '' = no reason recorded
  refs     TEXT NOT NULL DEFAULT '[]',
  withheld TEXT NOT NULL DEFAULT '', -- a reason word when the why is held back
  until    TEXT NOT NULL DEFAULT '', -- when a held-back why is due, YYYY-MM-DD
  origin   TEXT NOT NULL             -- elevenbox | hand | carloku
);
CREATE INDEX IF NOT EXISTS access_ts ON access_rows(ts);

CREATE TABLE IF NOT EXISTS prompt_sessions (
  id          TEXT PRIMARY KEY,
  contributor TEXT NOT NULL,
  started     INTEGER NOT NULL,
  ended       INTEGER NOT NULL,
  models      TEXT NOT NULL DEFAULT '',
  prompts     INTEGER NOT NULL DEFAULT 0,
  redactions  INTEGER NOT NULL DEFAULT 0,
  title       TEXT NOT NULL DEFAULT '',
  link        TEXT NOT NULL DEFAULT '', -- the GitHub issue or PR it is about
  link_title  TEXT NOT NULL DEFAULT '',
  withheld    TEXT NOT NULL DEFAULT '', -- the tombstone's reason
  transcript  TEXT NOT NULL DEFAULT '', -- archive path of the .jsonl
  out_tokens  INTEGER,                  -- NULL = not counted
  origin      TEXT NOT NULL             -- registry | amadan
);
CREATE INDEX IF NOT EXISTS prompt_sessions_started ON prompt_sessions(started);

CREATE TABLE IF NOT EXISTS prompts (
  session TEXT NOT NULL,
  n       INTEGER NOT NULL,
  ts      INTEGER NOT NULL,
  text    TEXT NOT NULL,
  PRIMARY KEY (session, n)
);

CREATE TABLE IF NOT EXISTS carbon_built (
  id            INTEGER PRIMARY KEY,
  period_start  INTEGER NOT NULL,
  period_end    INTEGER NOT NULL,
  source        TEXT NOT NULL,
  basis         TEXT NOT NULL,       -- measured | extrapolated
  sessions      INTEGER,
  output_tokens INTEGER NOT NULL,
  kg_low        REAL NOT NULL,
  kg_central    REAL NOT NULL,
  kg_high       REAL NOT NULL,
  note          TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS usage (
  entry      TEXT PRIMARY KEY,       -- Amadan ledger entry id
  ts         INTEGER NOT NULL,
  branch     TEXT NOT NULL,
  session    TEXT NOT NULL DEFAULT '',
  model      TEXT NOT NULL DEFAULT '',
  tok_in     INTEGER NOT NULL DEFAULT 0,
  tok_cache_read INTEGER NOT NULL DEFAULT 0,
  tok_cache_new  INTEGER NOT NULL DEFAULT 0,
  tok_out    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS amadan_entries (
  entry    TEXT PRIMARY KEY,
  branch   TEXT NOT NULL,
  ts       INTEGER NOT NULL,
  type     TEXT NOT NULL,
  author   TEXT NOT NULL DEFAULT '',
  session  TEXT NOT NULL DEFAULT '',
  model    TEXT NOT NULL DEFAULT '',
  text     TEXT NOT NULL DEFAULT '',
  withheld INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS hardening (
  label   TEXT PRIMARY KEY,
  ts      INTEGER NOT NULL,
  open    INTEGER NOT NULL,          -- 1 = something answered on :22
  banner  TEXT NOT NULL DEFAULT ''   -- "ssh" | "" (never the version string)
);

CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL);
`

func openDB(path string) (*DB, error) {
	d, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	d.SetMaxOpenConns(1)
	for _, p := range []string{"PRAGMA journal_mode=WAL", "PRAGMA busy_timeout=5000", "PRAGMA synchronous=NORMAL"} {
		if _, err := d.Exec(p); err != nil {
			return nil, err
		}
	}
	if _, err := d.Exec(schema); err != nil {
		return nil, err
	}
	return &DB{sql: d}, nil
}

func (db *DB) get(k string) string {
	var v string
	_ = db.sql.QueryRow(`SELECT v FROM kv WHERE k=?`, k).Scan(&v)
	return v
}

func (db *DB) set(k, v string) {
	_, _ = db.sql.Exec(`INSERT INTO kv(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v`, k, v)
}

// getTime reads a kv entry written by setTime; zero when absent.
func (db *DB) getTime(k string) time.Time {
	t, err := time.Parse(time.RFC3339, db.get(k))
	if err != nil {
		return time.Time{}
	}
	return t
}

func (db *DB) setTime(k string, t time.Time) { db.set(k, t.UTC().Format(time.RFC3339)) }
