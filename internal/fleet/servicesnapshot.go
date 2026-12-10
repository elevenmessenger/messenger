// 🤖 `lchat service snapshot <name>` — a consistent copy of one sibling
// service's database, streamed to stdout, for seeding its Carloku app.
//
// Why: moving push, connect, home, cloud, fetch or the tunnel gateway to
// Carloku keeps their state (relay tokens, broker tokens, accounts and
// passkeys, the Stripe ledger, fetch's /img signing key, relay hostname
// claims) only if the new instance starts from a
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

package fleet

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

	"lchat/internal/cli"
)

// serviceSnapshotDir is where the sibling services keep their databases
// (deploy/systemd/lchat-<name>.service: --db /data/<name>.db). A var so
// tests can aim it at a temp dir.
var serviceSnapshotDir = "/data"

// serviceSnapshotDBs is the closed set of services this verb will copy, each
// with its database's file name in serviceSnapshotDir. links has no
// database and the router registry stays on the box. 🤖 The tunnel gateway's
// only state is its relay claims (keypair → r-<slug> hostname), which it has
// always kept in tunnel-claims.db rather than tunnel.db.
var serviceSnapshotDBs = map[string]string{
	"push": "push.db", "connect": "connect.db", "home": "home.db", "cloud": "cloud.db", "fetch": "fetch.db",
	"tunnel": "tunnel-claims.db",
}

func RunService(args []string) {
	usage := "usage: lchat service snapshot <%[1]s> > file.db\n" +
		"       lchat service env-export [--names] <%[2]s> | <consumer>\n\n" +
		"  snapshot    stream a consistent copy of the service's database to stdout\n" +
		"              (as root; pipe it to a 0600 file, never a terminal)\n" +
		"  env-export  print /data/<svc>.env verbatim (SECRETS: pipe it, never a terminal);\n" +
		"              --names prints only the key names, safe on a terminal"
	if len(args) < 2 || (args[0] != "snapshot" && args[0] != "env-export") {
		cli.Die(usage, strings.Join(serviceNamesSorted(), "|"), strings.Join(serviceEnvNames(), "|"))
	}
	if args[0] == "env-export" {
		runServiceEnvExport(args[1:])
		return
	}
	name := args[1]
	file, ok := serviceSnapshotDBs[name]
	if !ok {
		cli.Die("service snapshot: %q is not one of %s", name, strings.Join(serviceNamesSorted(), ", "))
	}
	if fi, err := os.Stdout.Stat(); err == nil && fi.Mode()&os.ModeCharDevice != 0 {
		cli.Die("service snapshot: stdout is a terminal — redirect it to a file")
	}
	n, err := snapshotServiceDB(filepath.Join(serviceSnapshotDir, file), os.Stdout)
	if err != nil {
		cli.Die("service snapshot %s: %v", name, err)
	}
	fmt.Fprintf(os.Stderr, "service snapshot %s: %d bytes\n", name, n)
}

// runServiceEnvExport prints a sibling service's /data/<svc>.env. Those files
// are 0600 lchat, so operators can't read them; this root verb (under the
// existing sudo grant) is how the box's exact file reaches a secrets store
// without the values crossing a screen. Verbatim, comments included, so the
// copy is byte-identical to what the service runs on. --names is the safe
// peek: key names only.
func runServiceEnvExport(args []string) {
	namesOnly := false
	var rest []string
	for _, a := range args {
		if a == "--names" {
			namesOnly = true
		} else {
			rest = append(rest, a)
		}
	}
	if len(rest) != 1 {
		cli.Die("usage: lchat service env-export [--names] <%s>", strings.Join(serviceEnvNames(), "|"))
	}
	if !namesOnly {
		if fi, err := os.Stdout.Stat(); err == nil && fi.Mode()&os.ModeCharDevice != 0 {
			cli.Die("service env-export: SECRETS: stdout is a terminal. Pipe it somewhere (or use --names to list key names only)")
		}
	}
	if err := serviceEnvExport(serviceSnapshotDir, rest[0], namesOnly, os.Stdout); err != nil {
		cli.Die("service env-export: %v", err)
	}
}

// serviceEnvExport is runServiceEnvExport's testable core.
func serviceEnvExport(dataDir, name string, namesOnly bool, w io.Writer) error {
	if _, ok := serviceSnapshotDBs[name]; !ok && name != "links" {
		return fmt.Errorf("%q is not one of %s", name, strings.Join(serviceEnvNames(), ", "))
	}
	b, err := os.ReadFile(filepath.Join(dataDir, name+".env"))
	if err != nil {
		return err
	}
	if !namesOnly {
		_, err = w.Write(b)
		return err
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if k, _, ok := strings.Cut(line, "="); ok {
			fmt.Fprintln(w, strings.TrimSpace(k))
		}
	}
	return nil
}

// serviceEnvNames is the snapshot set plus links: it has no database but does
// have an env file the operator needs to carry.
func serviceEnvNames() []string {
	return append(serviceNamesSorted(), "links")
}

func serviceNamesSorted() []string {
	out := make([]string, 0, len(serviceSnapshotDBs))
	for n := range serviceSnapshotDBs {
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
