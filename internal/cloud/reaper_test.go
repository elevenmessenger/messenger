package cloud

import (
	"net/http"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"lchat/internal/controlapi"
	"lchat/internal/httpjson"
)

// ---- ledger query -------------------------------------------------------------

func TestSpacesOlderThan(t *testing.T) {
	db := openTestStore(t)
	insertSpaceRow(t, db, "old.11ch.at", 1000)
	insertSpaceRow(t, db, "mid.11ch.at", 2000)
	insertSpaceRow(t, db, "new.11ch.at", 5000)
	// a pending create (NULL host) is never a candidate
	if _, err := db.sql.Exec(`INSERT INTO spaces(host, caller_id, requester, created_at) VALUES(NULL,'c','r',1)`); err != nil {
		t.Fatal(err)
	}

	got, err := db.spacesOlderThan(2000)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 {
		t.Fatalf("candidates = %d, want 2 (old, mid)", len(got))
	}
	if got[0].Host != "old.11ch.at" || got[1].Host != "mid.11ch.at" {
		t.Errorf("order = %s, %s (want old, mid, oldest first)", got[0].Host, got[1].Host)
	}
}

// ---- the reaper ---------------------------------------------------------------

func TestReapOnceReclaimsOnlyOldEmpties(t *testing.T) {
	db := openTestStore(t)
	now := time.Unix(2_000_000_000, 0)
	old := now.Add(-20 * 24 * time.Hour).Unix()
	recent := now.Add(-1 * 24 * time.Hour).Unix()
	// Both have the 1 pre-seeded admin (realistic); setup_complete is the signal.
	unclaimedID := insertSpaceRow(t, db, "unclaimed.11ch.at", old) // old + never set up → reaped
	claimedID := insertSpaceRow(t, db, "used.11ch.at", old)        // old + set up → kept
	insertSpaceRow(t, db, "young.11ch.at", recent)                 // too new → not a candidate

	deleted := map[string]bool{}
	sock := reapControl(t,
		map[string]int{"unclaimed.11ch.at": 1, "used.11ch.at": 1},
		map[string]bool{"used.11ch.at": true}, // only used.* completed setup
		nil,                                   // neither has content
		deleted, nil)
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t", reapAfter: 14 * 24 * time.Hour}

	reaped, kept := s.reapOnce(now)
	if reaped != 1 || kept != 1 {
		t.Fatalf("reaped=%d kept=%d, want 1/1", reaped, kept)
	}
	if !deleted["unclaimed.11ch.at"] {
		t.Error("the old never-set-up space should have been deleted")
	}
	if deleted["used.11ch.at"] {
		t.Error("a space that completed setup must NEVER be reaped")
	}
	// ledger: unclaimed gone, used + young remain
	if _, ok, _ := db.spaceOwnedByID(t, unclaimedID); ok {
		t.Error("reaped space should be cleared from the ledger")
	}
	if _, ok, _ := db.spaceOwnedByID(t, claimedID); !ok {
		t.Error("kept space should remain in the ledger")
	}
}

func TestReapOnceKeepsSpaceWithContent(t *testing.T) {
	db := openTestStore(t)
	now := time.Unix(2_000_000_000, 0)
	old := now.Add(-20 * 24 * time.Hour).Unix()
	id := insertSpaceRow(t, db, "hascontent.11ch.at", old) // old + never set up + 1 member, BUT has content

	deleted := map[string]bool{}
	sock := reapControl(t,
		map[string]int{"hascontent.11ch.at": 1},
		nil, // never set up
		map[string]bool{"hascontent.11ch.at": true}, // ...but has a message/thread
		deleted, nil)
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t", reapAfter: 14 * 24 * time.Hour}

	reaped, kept := s.reapOnce(now)
	if reaped != 0 || kept != 1 {
		t.Fatalf("reaped=%d kept=%d, want 0/1 (content protects it)", reaped, kept)
	}
	if deleted["hascontent.11ch.at"] {
		t.Error("a space with content must NEVER be reaped")
	}
	if _, ok, _ := db.spaceOwnedByID(t, id); !ok {
		t.Error("a space with content should remain in the ledger")
	}
}

func TestReapOnceCapsPerSweep(t *testing.T) {
	db := openTestStore(t)
	now := time.Unix(2_000_000_000, 0)
	old := now.Add(-20 * 24 * time.Hour).Unix()
	members := map[string]int{}
	for i := 0; i < 5; i++ { // 5 reapable candidates
		h := "dead" + strconv.Itoa(i) + ".11ch.at"
		insertSpaceRow(t, db, h, old)
		members[h] = 1 // all never-set-up, 1 member, no content
	}

	deleted := map[string]bool{}
	sock := reapControl(t, members, nil, nil, deleted, nil)
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t", reapAfter: 14 * 24 * time.Hour, reapMax: 2}

	reaped, _ := s.reapOnce(now)
	if reaped != 2 || len(deleted) != 2 {
		t.Fatalf("reaped=%d deleted=%d, want 2/2 (per-sweep cap)", reaped, len(deleted))
	}
	// the other 3 survive this sweep, to be handled by the next one
	if remaining, _ := db.spacesOlderThan(now.Unix()); len(remaining) != 3 {
		t.Errorf("remaining candidates = %d, want 3 (deferred, not lost)", len(remaining))
	}
}

func TestReapOnceDryRunDeletesNothing(t *testing.T) {
	db := openTestStore(t)
	now := time.Unix(2_000_000_000, 0)
	old := now.Add(-20 * 24 * time.Hour).Unix()
	insertSpaceRow(t, db, "unclaimed.11ch.at", old)

	deleted := map[string]bool{}
	sock := reapControl(t, map[string]int{"unclaimed.11ch.at": 1}, nil, nil, deleted, nil)
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t", reapAfter: 14 * 24 * time.Hour, reapDryRun: true}

	reaped, _ := s.reapOnce(now)
	if reaped != 0 {
		t.Errorf("dry-run reaped = %d, want 0", reaped)
	}
	if len(deleted) != 0 {
		t.Errorf("dry-run must not delete anything, got %v", deleted)
	}
}

func TestReapOnceSkipsWhenStatsUnavailable(t *testing.T) {
	db := openTestStore(t)
	now := time.Unix(2_000_000_000, 0)
	old := now.Add(-20 * 24 * time.Hour).Unix()
	insertSpaceRow(t, db, "flaky.11ch.at", old)

	deleted := map[string]bool{}
	// stats endpoint errors for this host → the reaper must skip, never delete.
	sock := reapControl(t, map[string]int{}, nil, nil, deleted, map[string]bool{"flaky.11ch.at": true})
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t", reapAfter: 14 * 24 * time.Hour}

	reaped, kept := s.reapOnce(now)
	if reaped != 0 || kept != 0 {
		t.Errorf("reaped=%d kept=%d, want 0/0 (skipped)", reaped, kept)
	}
	if deleted["flaky.11ch.at"] {
		t.Error("a space whose emptiness is unknown must NOT be reaped")
	}
}

// ---- helpers ------------------------------------------------------------------

func openTestStore(t *testing.T) *store {
	t.Helper()
	db, err := openStore(filepath.Join(t.TempDir(), "cloud.db"))
	if err != nil {
		t.Fatal(err)
	}
	return db
}

func insertSpaceRow(t *testing.T, db *store, host string, createdAt int64) int64 {
	t.Helper()
	res, err := db.sql.Exec(
		`INSERT INTO spaces(host, caller_id, requester, created_at) VALUES(?, 'c', 'r', ?)`, host, createdAt)
	if err != nil {
		t.Fatal(err)
	}
	id, err := res.LastInsertId()
	if err != nil {
		t.Fatal(err)
	}
	return id
}

// spaceOwnedByID reports whether a ledger row still exists (test-only lookup).
func (db *store) spaceOwnedByID(t *testing.T, id int64) (string, bool, error) {
	t.Helper()
	var host string
	err := db.sql.QueryRow(`SELECT COALESCE(host,'') FROM spaces WHERE id = ?`, id).Scan(&host)
	if err != nil {
		return "", false, nil
	}
	return host, true, nil
}

// reapControl serves a stand-in control daemon (on a socket, via the existing
// fakeControl helper) answering the reaper's stats + delete calls: GET stats
// returns member count + setup_complete (or 500 when statsErr[host]); DELETE
// records the host.
func reapControl(t *testing.T, members map[string]int, setup, content, deleted, statsErr map[string]bool) string {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /instances/{host}/stats", func(w http.ResponseWriter, r *http.Request) {
		h := r.PathValue("host")
		if statsErr[h] {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"members": members[h], "setup_complete": setup[h], "has_content": content[h]})
	})
	mux.HandleFunc("DELETE /instances/{host}", func(w http.ResponseWriter, r *http.Request) {
		deleted[r.PathValue("host")] = true
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
	})
	return fakeControl(t, mux.ServeHTTP)
}

func itoa(n int64) string { return strconv.FormatInt(n, 10) }
