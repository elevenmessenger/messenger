package messenger

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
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
	if got.Name != "" {
		t.Fatalf("an unnamed space must not report the default name: %q", got.Name)
	}
	if err := srv.db.setGroupName("Harbour"); err != nil {
		t.Fatal(err)
	}
	// Only where the Privacy text says so: a space with no plan isn't hosted by us.
	if err := srv.reportSpaceStats(); err != nil || got.Name != "" {
		t.Fatalf("a space that doesn't say so reported its name: %q %v", got.Name, err)
	}
	srv.entitlement = "free"
	if err := srv.reportSpaceStats(); err != nil || got.Name != "Harbour" {
		t.Fatalf("a public name is reported: %q %v", got.Name, err)
	}
	// Sealed: even a name left behind in the plaintext column stays here.
	if err := srv.db.setConfig("branding_sealed", "1"); err != nil {
		t.Fatal(err)
	}
	got = controlapi.Stats{}
	if err := srv.reportSpaceStats(); err != nil || got.Name != "" {
		t.Fatalf("a sealed name was reported: %q %v", got.Name, err)
	}
	// A refused token surfaces as an error.
	srv.meterToken = "wrong"
	if err := srv.reportSpaceStats(); err == nil {
		t.Fatal("a refused meter token must be an error")
	}
}

// Sealing a space's name reports at once, so cloud drops its copy now and not
// at the next daily report.
func TestSealingReportsAtOnce(t *testing.T) {
	reports := make(chan controlapi.Stats, 1)
	cloudTS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var st controlapi.Stats
		_ = json.NewDecoder(r.Body).Decode(&st)
		reports <- st
	}))
	defer cloudTS.Close()
	ts, srv := newTestServer(t)
	srv.meterURL, srv.meterToken, srv.entitlement = cloudTS.URL+"/api/usage", "meter-tok", "free"
	if err := srv.db.setGroupName("Harbour"); err != nil {
		t.Fatal(err)
	}
	body := []byte(`{"branding_blob":"b","branding_salt":"s","branding_key_sealed":"k"}`)
	if r := adminReq(t, "POST", ts.URL+"/api/admin/branding/seal", "application/json", body); r.StatusCode != http.StatusOK {
		t.Fatalf("seal: %d", r.StatusCode)
	}
	select {
	case st := <-reports:
		if st.Name != "" {
			t.Fatalf("reported %q after sealing", st.Name)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no report after sealing")
	}
}
