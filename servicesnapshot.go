// 🤖 `lchat service snapshot <name>` — a consistent copy of one sibling
// service's database, streamed to stdout, for seeding its Carloku app.
//
// Why: moving push, connect, home, cloud or fetch to Carloku keeps their
// state (relay tokens, broker tokens, accounts and passkeys, the Stripe
// ledger, fetch's /img signing key) only if the new instance starts from a
// copy of the old database (`carlos instances create --seed-file`). The
// databases live in /data, which operators can't read: this is the narrow
// root verb that hands one out, under the existing sudoers grant for
// /opt/lchat/lchat (no new allowlist line). `ops carloku service cutover`
// runs it as `ssh <box> sudo -n /opt/lchat/lchat service snapshot <name> >
// <0600 file>`.
//
// How: VACUUM INTO a private temp directory beside the database (same disk,
// so no /tmp size surprise), an integrity check of the copy, then the bytes
// to stdout and the copy deleted. VACUUM INTO reads one transaction, so the
// copy is consistent even while the service keeps writing; the overlap-style
// cutovers rely on exactly that.
//
// It only ever reads the named service's database, and refuses to write a
// database to a terminal.
package main

import (
	"context"
	"database/sql"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// serviceSnapshotDir is where the sibling services keep their databases
// (deploy/systemd/lchat-<name>.service: --db /data/<name>.db). A var so
// tests can aim it at a temp dir.
var serviceSnapshotDir = "/data"

// serviceSnapshotNames is the closed set of services this verb will copy.
// links has no database; tunnel and the router registry stay on the box.
var serviceSnapshotNames = map[string]bool{"push": true, "connect": true, "home": true, "cloud": true, "fetch": true}

func runServiceCmd(args []string) {
	if len(args) < 2 || args[0] != "snapshot" {
		die("usage: lchat service snapshot <%s> > file.db\n\n"+
			"  snapshot  stream a consistent copy of the service's database to stdout\n"+
			"            (as root; pipe it to a 0600 file, never a terminal)", strings.Join(serviceNamesSorted(), "|"))
	}
	name := args[1]
	if !serviceSnapshotNames[name] {
		die("service snapshot: %q is not one of %s", name, strings.Join(serviceNamesSorted(), ", "))
	}
	if fi, err := os.Stdout.Stat(); err == nil && fi.Mode()&os.ModeCharDevice != 0 {
		die("service snapshot: stdout is a terminal — redirect it to a file")
	}
	n, err := snapshotServiceDB(filepath.Join(serviceSnapshotDir, name+".db"), os.Stdout)
	if err != nil {
		die("service snapshot %s: %v", name, err)
	}
	fmt.Fprintf(os.Stderr, "service snapshot %s: %d bytes\n", name, n)
}

func serviceNamesSorted() []string {
	out := make([]string, 0, len(serviceSnapshotNames))
	for n := range serviceSnapshotNames {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}

// snapshotServiceDB writes a consistent, integrity-checked copy of dbPath to
// w and returns its size. The intermediate copy lives in a 0700 temp dir
// beside dbPath and is always removed.
func snapshotServiceDB(dbPath string, w io.Writer) (int64, error) {
	if _, err := os.Stat(dbPath); err != nil {
		return 0, err
	}
	dir, err := os.MkdirTemp(filepath.Dir(dbPath), ".snapshot-")
	if err != nil {
		return 0, err
	}
	defer os.RemoveAll(dir)
	copyPath := filepath.Join(dir, "snapshot.db")

	// A mode=ro open still creates <db>-wal/-shm when absent, and this runs
	// as root: hand any it made back to the service user (updater.go has the
	// same hazard and the same repair).
	defer repairDBSidecarOwnership(dbPath)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	if err := vacuumInto(ctx, "file:"+dbPath+"?mode=ro&_pragma=busy_timeout(10000)", copyPath); err != nil {
		return 0, err
	}
	if err := integrityOK(ctx, copyPath); err != nil {
		return 0, err
	}
	f, err := os.Open(copyPath)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	return io.Copy(w, f)
}

func vacuumInto(ctx context.Context, dsn, dest string) error {
	conn, err := sql.Open("sqlite", dsn)
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetMaxOpenConns(1)
	if _, err := conn.ExecContext(ctx, "VACUUM INTO ?", dest); err != nil {
		return fmt.Errorf("vacuum into: %w", err)
	}
	return nil
}

func integrityOK(ctx context.Context, path string) error {
	conn, err := sql.Open("sqlite", "file:"+path+"?mode=ro")
	if err != nil {
		return err
	}
	defer conn.Close()
	var res string
	if err := conn.QueryRowContext(ctx, "PRAGMA integrity_check").Scan(&res); err != nil {
		return fmt.Errorf("integrity check: %w", err)
	}
	if res != "ok" {
		return fmt.Errorf("integrity check of the copy failed: %s", res)
	}
	return nil
}
