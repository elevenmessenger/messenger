package main

import (
	"context"
	"database/sql"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Box-side instance state the control daemon (controld.go) reads and writes
// on the cloud's behalf: claimed-ness for the reaper, storage bytes for the
// meter, the trash purge, and quota/meter env updates. The cloud itself only
// ever sees these through controld's API.

// ---- "never claimed" signal ------------------------------------------------------

// instanceStatus reads a space's claimed-ness from its DB, READ-ONLY (safe
// against the live instance — no migrations, no writes). For a hibernating
// space this is also wake-free by construction: an asleep instance's local DB
// is the warm cache the activator left at its last sleep (on one box it is the
// newest truth — S3 only ever holds what was checkpointed FROM it), so the
// answer comes straight off the file with no socket touched. A hibernating
// space that has NEVER woken has no DB at all — os.Stat propagates not-exist
// and the stats handler (controld.go) answers definitionally from the registry
// instead: members 0, never set up, no content.
//
// "Never claimed" is NOT "zero members": add-instance pre-seeds the admin user
// so the setup invite has an identity to ship, and claiming BECOMES that same
// user — so a space has exactly one member whether or not anyone ever set it up.
// (The pre-seed happens at setup-invite mint time, i.e. against a RUNNING
// instance: for a hibernating create that's the create-path's readiness probe —
// its first wake — so a woken-at-create space has the one admin; a never-woken
// one has none.) The real signal is `setup_complete`: absent until the admin
// finishes the setup conversation (markSetupComplete), then "1". members is
// returned too, as a belt-and-suspenders guard (don't reap if anyone beyond the
// seeded admin joined).
func instanceStatus(host string) (members, people int, setupComplete, hasContent bool, err error) {
	path := filepath.Join(instanceDataDir, host+".db")
	if _, err := os.Stat(path); err != nil {
		return 0, 0, false, false, err // not-exist propagates → the caller answers unknown_host
	}
	conn, err := sql.Open("sqlite", "file:"+path+"?mode=ro&_pragma=busy_timeout(3000)")
	if err != nil {
		return 0, 0, false, false, err
	}
	defer conn.Close()
	conn.SetMaxOpenConns(1)
	return spaceStatusFrom(conn)
}

// spaceStatusFrom reads the four facts the meter and the reaper decide from,
// out of one space's database. Shared by controld (reading another space's
// file, read-only) and the space itself (its own report to cloud,
// spacestats.go), so both sides count the same way.
func spaceStatusFrom(conn *sql.DB) (members, people int, setupComplete, hasContent bool, err error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := conn.QueryRowContext(ctx, "SELECT COUNT(*) FROM users").Scan(&members); err != nil {
		return 0, 0, false, false, err
	}
	// people is the billable head count: members who aren't agents — per-seat
	// billing must never charge for Claude or Eleven. Like the tombstone note
	// below, this reads OTHER instances' DB files, which may predate is_agent;
	// a failed count falls back to the full member count rather than erroring
	// the whole stats read.
	people = members
	var np int
	if err := conn.QueryRowContext(ctx, "SELECT COUNT(*) FROM users WHERE COALESCE(is_agent, 0) = 0").Scan(&np); err == nil {
		people = np
	}
	var v string
	switch err := conn.QueryRowContext(ctx, "SELECT value FROM config WHERE key='setup_complete'").Scan(&v); err {
	case nil, sql.ErrNoRows: // absent = never set up
	default:
		return 0, 0, false, false, err
	}
	// hasContent guards against a false positive: any message or thread means the
	// space was actually used, so it's never reaped no matter what setup_complete
	// says. EXISTS short-circuits, so this stays O(1) even on a large DB.
	// NB: delete tombstones (#581) count as "content" here. That's deliberate:
	// this runs against OTHER instances' DB files, which may predate the
	// tombstone_of column (filtering on it would error), and a tombstone means
	// someone really used the space — erring protective is the guard's job.
	var hasMsg, hasThread int
	if err := conn.QueryRowContext(ctx,
		"SELECT EXISTS(SELECT 1 FROM messages), EXISTS(SELECT 1 FROM threads)").Scan(&hasMsg, &hasThread); err != nil {
		return 0, 0, false, false, err
	}
	return members, people, v == "1", hasMsg == 1 || hasThread == 1, nil
}

// ---- trash purge -----------------------------------------------------------------

// trashDirTime returns when a /data/trash entry was archived. deleteInstance
// names them "<host>-<unix>"; trust that suffix, falling back to the dir mtime.
func trashDirTime(name string, info os.FileInfo) time.Time {
	if i := strings.LastIndexByte(name, '-'); i >= 0 {
		if sec, err := strconv.ParseInt(name[i+1:], 10, 64); err == nil && sec > 0 {
			return time.Unix(sec, 0)
		}
	}
	if info != nil {
		return info.ModTime()
	}
	return time.Time{}
}

// purgeTrash removes archived spaces older than keep, returning how many it
// removed. Pure but for the filesystem, so it's directly testable.
func purgeTrash(trashDir string, keep time.Duration, now time.Time) (int, error) {
	entries, err := os.ReadDir(trashDir)
	if os.IsNotExist(err) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	cutoff := now.Add(-keep)
	removed := 0
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		info, _ := e.Info()
		if trashDirTime(e.Name(), info).Before(cutoff) {
			if err := os.RemoveAll(filepath.Join(trashDir, e.Name())); err != nil {
				log.Printf("controld: trash purge %s: %v", e.Name(), err)
				continue
			}
			removed++
		}
	}
	return removed, nil
}

// runTrashPurge sweeps /data/trash once at startup then daily. keep<=0 disables it.
func runTrashPurge(keep time.Duration) {
	if keep <= 0 {
		return
	}
	trashDir := filepath.Join(instanceDataDir, "trash")
	log.Printf("controld: trash purge on — reclaims archived spaces older than %s", keep)
	for {
		if n, err := purgeTrash(trashDir, keep, time.Now()); err != nil {
			log.Printf("controld: trash purge: %v", err)
		} else if n > 0 {
			log.Printf("controld: trash purge removed %d archived space(s)", n)
		}
		time.Sleep(24 * time.Hour)
	}
}

// ---- measuring storage ---------------------------------------------------------

// storageBytesForDB sums the on-disk footprint of an instance rooted at its DB
// path: the SQLite files (db, -wal, -shm) plus the attachment blob dir
// (<db-sans-ext>-blobs/, the disk blob store's layout — db.go). Pure but for
// the filesystem, so it's directly testable.
//
// Slice-1 honesty: a hibernating space whose local copy has been cleaned away
// measures as only what remains on disk; measuring the S3 prefix instead is
// follow-up work in #668. Today the activator keeps local copies, so this is
// the fleet's truth in practice.
func storageBytesForDB(dbPath string) int64 {
	var total int64
	for _, suffix := range []string{"", "-wal", "-shm"} {
		if info, err := os.Stat(dbPath + suffix); err == nil {
			total += info.Size()
		}
	}
	blobDir := strings.TrimSuffix(dbPath, filepath.Ext(dbPath)) + "-blobs"
	_ = filepath.WalkDir(blobDir, func(_ string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil // unreadable entries just don't count; never fail a sweep
		}
		if info, err := d.Info(); err == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}

// instanceStorageBytes measures one hosted instance.
func instanceStorageBytes(host string) int64 {
	return storageBytesForDB(filepath.Join(instanceDataDir, host+".db"))
}

// ---- applying quota + meter config ---------------------------------------------

// instanceEnvMu serializes every read-modify-write of instance env files.
// controld's quota and meter pushes arrive on separate request goroutines
// (a Stripe webhook and the sweep can land together) and write DIFFERENT
// keys to the SAME file — unserialized, the loser's read-before-write
// snapshot would silently drop the winner's keys, and because both callers
// record success in the ledger, nothing would ever retry. One process-wide
// mutex is plenty at this scale; per-host granularity would buy nothing.
var instanceEnvMu sync.Mutex

// updateInstanceEnv applies one mutation to an env file under the lock —
// the only correct way to touch an instance env after the daemon is up.
func updateInstanceEnv(envPath string, mutate func(env map[string]string)) error {
	instanceEnvMu.Lock()
	defer instanceEnvMu.Unlock()
	env, err := readEnvFile(envPath)
	if err != nil {
		return err
	}
	mutate(env)
	return writeEnvFile(envPath, env)
}

// setInstanceQuota upserts LCHAT_BLOB_QUOTA_BYTES in an instance's env file
// (0 removes it — back to the compiled default) and, when entitlement is
// non-empty, mirrors LCHAT_ENTITLEMENT ("free"/"paid"/"demo" — the UI's
// billing-affordance / demo-band gate) in the same write, preserving every
// other var.
func setInstanceQuota(envPath string, quota int64, entitlement string) error {
	return updateInstanceEnv(envPath, func(env map[string]string) {
		if quota <= 0 {
			delete(env, "LCHAT_BLOB_QUOTA_BYTES")
		} else {
			env["LCHAT_BLOB_QUOTA_BYTES"] = strconv.FormatInt(quota, 10)
		}
		if entitlement != "" {
			env["LCHAT_ENTITLEMENT"] = entitlement
		}
	})
}

// setInstanceMeter upserts LCHAT_METER_URL + LCHAT_METER_TOKEN in an
// instance's env file (both empty removes the pair — metering off),
// preserving every other var. The controld half of the meter-token push,
// next to its quota sibling.
func setInstanceMeter(envPath, url, token string) error {
	return updateInstanceEnv(envPath, func(env map[string]string) {
		if url == "" {
			delete(env, "LCHAT_METER_URL")
			delete(env, "LCHAT_METER_TOKEN")
		} else {
			env["LCHAT_METER_URL"] = url
			env["LCHAT_METER_TOKEN"] = token
		}
	})
}
