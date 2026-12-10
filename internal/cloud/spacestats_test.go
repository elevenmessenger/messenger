package cloud

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/controlapi"
	"lchat/internal/tokens"
)

// A report older than the freshness window no longer outranks controld.
func TestStaleSpaceReportFallsBack(t *testing.T) {
	db := openTestStore(t)
	id := insertSpaceRow(t, db, "space.11ch.at", 1000)
	old := time.Now().Add(-spaceReportFresh - time.Hour).Unix()
	if err := db.recordSpaceReport(id, controlapi.Stats{Members: 3, People: 3}, old); err != nil {
		t.Fatal(err)
	}
	cs := &server{db: db}
	if _, err := cs.spaceStats(id, "space.11ch.at"); err == nil {
		t.Fatal("a stale report must fall back to controld, which isn't configured here")
	}
}

// Nonsense counts are refused.
func TestSpaceStatsRejectsBadCounts(t *testing.T) {
	db := openTestStore(t)
	id := insertSpaceRow(t, db, "space.11ch.at", 1000)
	_ = db.setMeterTokenHash(id, tokens.Hash("meter-tok"))
	cs := &server{db: db}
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

// A space's own report (the controlapi.Stats a space POSTs with its meter
// token) is recorded, and spaceStats then prefers it over asking controld.
func TestSpaceStatsHandlerRecordsReport(t *testing.T) {
	db := openTestStore(t)
	id := insertSpaceRow(t, db, "space.11ch.at", 1000)
	if err := db.setMeterTokenHash(id, tokens.Hash("meter-tok")); err != nil {
		t.Fatal(err)
	}
	cs := &server{db: db}
	post := func(token string) int {
		body, _ := json.Marshal(controlapi.Stats{Members: 2, People: 2, HasContent: true})
		req := httptest.NewRequest("POST", "/api/space-stats", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		rec := httptest.NewRecorder()
		cs.spaceStatsHandler(rec, req)
		return rec.Code
	}
	if code := post("meter-tok"); code != http.StatusOK {
		t.Fatalf("report: HTTP %d", code)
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
	// A wrong token is refused.
	if code := post("wrong"); code == http.StatusOK {
		t.Fatal("a wrong meter token must be refused")
	}
}
