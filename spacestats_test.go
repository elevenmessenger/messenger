package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/controlapi"
)

func TestSpaceStatsURL(t *testing.T) {
	for in, want := range map[string]string{
		"https://cloud.elevenmessenger.com/api/usage":  "https://cloud.elevenmessenger.com/api/space-stats",
		"https://cloud.elevenmessenger.com/api/usage/": "https://cloud.elevenmessenger.com/api/space-stats",
	} {
		if got := spaceStatsURL(in); got != want {
			t.Fatalf("%s: got %s, want %s", in, got, want)
		}
	}
}

// 🤖 End to end: a real space reports to a real cloud handler with its meter
// token; cloud records it, and the meter and reaper then read the report
// instead of asking controld (which can't see a space on Carloku).
func TestSpaceReportsItsOwnStats(t *testing.T) {
	db := openTestCloudDB(t)
	id := insertSpaceRow(t, db, "space.11ch.at", 1000)
	if err := db.setMeterTokenHash(id, hashToken("meter-tok")); err != nil {
		t.Fatal(err)
	}
	cs := &cloudServer{db: db}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/space-stats", cs.spaceStatsHandler)
	cloudTS := httptest.NewServer(mux)
	defer cloudTS.Close()

	_, srv := newTestServer(t)
	joinedMember(t, srv, "Ana")
	joinedMember(t, srv, "Ben")
	srv.meterURL = cloudTS.URL + "/api/usage"
	srv.meterToken = "meter-tok"
	if err := srv.reportSpaceStats(); err != nil {
		t.Fatalf("report: %v", err)
	}
	st, at, err := db.spaceReport(id)
	if err != nil || at == 0 {
		t.Fatalf("not recorded: %v", err)
	}
	if st.Members != 2 || st.People != 2 || !st.HasContent {
		t.Fatalf("recorded %+v", st)
	}
	// Fresh report wins: no controld is configured, so this would error.
	got, err := cs.spaceStats(id, "space.11ch.at")
	if err != nil || got.Members != 2 {
		t.Fatalf("spaceStats should use the report: %+v %v", got, err)
	}
	// A wrong token is refused and records nothing new.
	srv.meterToken = "wrong"
	if err := srv.reportSpaceStats(); err == nil {
		t.Fatal("a wrong meter token must be refused")
	}
}

// A report older than the freshness window no longer outranks controld.
func TestStaleSpaceReportFallsBack(t *testing.T) {
	db := openTestCloudDB(t)
	id := insertSpaceRow(t, db, "space.11ch.at", 1000)
	old := time.Now().Add(-spaceReportFresh - time.Hour).Unix()
	if err := db.recordSpaceReport(id, controlapi.Stats{Members: 3, People: 3}, old); err != nil {
		t.Fatal(err)
	}
	cs := &cloudServer{db: db}
	if _, err := cs.spaceStats(id, "space.11ch.at"); err == nil {
		t.Fatal("a stale report must fall back to controld, which isn't configured here")
	}
}

// Nonsense counts are refused.
func TestSpaceStatsRejectsBadCounts(t *testing.T) {
	db := openTestCloudDB(t)
	id := insertSpaceRow(t, db, "space.11ch.at", 1000)
	_ = db.setMeterTokenHash(id, hashToken("meter-tok"))
	cs := &cloudServer{db: db}
	for _, body := range []string{`{"members":1,"people":2}`, `{"members":-1}`, `{"storage_bytes":-5}`, `nope`} {
		req := httptest.NewRequest("POST", "/api/space-stats", strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer meter-tok")
		rec := httptest.NewRecorder()
		cs.spaceStatsHandler(rec, req)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("%s: got %d", body, rec.Code)
		}
	}
}
