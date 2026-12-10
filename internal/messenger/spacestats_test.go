package messenger

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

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

// 🤖 A real space reports its own stats to the cloud's space-stats endpoint
// with its meter token, in the controlapi.Stats shape the cloud records
// (internal/cloud tests the recording side) — so the meter and reaper can read
// the report instead of asking controld, which can't see a space on Carloku.
func TestSpaceReportsItsOwnStats(t *testing.T) {
	var got controlapi.Stats
	var auth string
	cloudTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/space-stats" {
			http.NotFound(w, r)
			return
		}
		auth = r.Header.Get("Authorization")
		if auth != "Bearer meter-tok" {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		_ = json.NewDecoder(r.Body).Decode(&got)
	}))
	defer cloudTS.Close()

	_, srv := newTestServer(t)
	joinedMember(t, srv, "Ana")
	joinedMember(t, srv, "Ben")
	srv.meterURL = cloudTS.URL + "/api/usage"
	srv.meterToken = "meter-tok"
	if err := srv.reportSpaceStats(); err != nil {
		t.Fatalf("report: %v", err)
	}
	if got.Members != 2 || got.People != 2 || !got.HasContent {
		t.Fatalf("reported %+v", got)
	}
	// A refused token surfaces as an error.
	srv.meterToken = "wrong"
	if err := srv.reportSpaceStats(); err == nil {
		t.Fatal("a refused meter token must be an error")
	}
}
