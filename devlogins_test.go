package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"testing"
)

// The one-click picker is a dev-only affordance: without JELLY_DEV_LOGINS
// wiring the endpoint must not exist, and with it the file round-trips.
func TestDevLoginsGating(t *testing.T) {
	ts, s, _, _ := newTestServer(t)

	resp, _ := http.Get(ts.URL + "/api/dev/logins")
	if resp.StatusCode != 404 {
		t.Fatalf("dev logins served without the flag: %d", resp.StatusCode)
	}
	resp.Body.Close()

	path := filepath.Join(t.TempDir(), "team.db.devlogins.json")
	blob, _ := json.Marshal(devLoginsFile{
		Team: "ACME Tools",
		Logins: []devLogin{
			{Name: "Sarah Chen", Email: "sarah@acme.test", Role: "owner", Fragment: "tok.priv"},
		},
	})
	os.WriteFile(path, blob, 0o600)
	s.devLoginsPath = path

	var got devLoginsFile
	getJSON(t, ts.URL+"/api/dev/logins", "", &got)
	if got.Team != "ACME Tools" || len(got.Logins) != 1 || got.Logins[0].Fragment != "tok.priv" {
		t.Fatalf("dev logins round-trip: %+v", got)
	}

	// Flag set but file missing (production accident) → still 404.
	s.devLoginsPath = filepath.Join(t.TempDir(), "absent.json")
	resp, _ = http.Get(ts.URL + "/api/dev/logins")
	if resp.StatusCode != 404 {
		t.Fatalf("missing file must 404: %d", resp.StatusCode)
	}
	resp.Body.Close()
}
