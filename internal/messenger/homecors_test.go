package messenger

import (
	"encoding/json"
	"net/http"
	"testing"
)

// 🤖 Home's list reads a space's name straight from the browser: only home's
// own origin may, and what it reads is what any stranger with the address sees.
func TestGroupNameReadableFromHome(t *testing.T) {
	ts, srv := newTestServer(t)
	if err := srv.db.setGroupName("26 Voices"); err != nil {
		t.Fatal(err)
	}
	get := func(origin string) (map[string]any, http.Header) {
		t.Helper()
		req, _ := http.NewRequest("GET", ts.URL+"/api/group", nil)
		if origin != "" {
			req.Header.Set("Origin", origin)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var m map[string]any
		if err := json.NewDecoder(resp.Body).Decode(&m); err != nil {
			t.Fatal(err)
		}
		return m, resp.Header
	}

	m, h := get(srv.homeOrigin)
	if got := h.Get("Access-Control-Allow-Origin"); got != srv.homeOrigin {
		t.Errorf("home's origin: Access-Control-Allow-Origin = %q, want %q", got, srv.homeOrigin)
	}
	if h.Get("Access-Control-Allow-Credentials") != "" {
		t.Error("home's origin must not be allowed to send cookies")
	}
	if m["name"] != "26 Voices" || m["name_set"] != true {
		t.Errorf("name = %v, name_set = %v", m["name"], m["name_set"])
	}
	for _, private := range []string{"admin_name", "admin_email", "description", "branding_blob"} {
		if _, there := m[private]; there {
			t.Errorf("%s is served without a member's token", private)
		}
	}
	for _, origin := range []string{"", "null", "https://evil.example", srv.homeOrigin + ".evil.example"} {
		_, h := get(origin)
		if got := h.Get("Access-Control-Allow-Origin"); got != "" {
			t.Errorf("origin %q: Access-Control-Allow-Origin = %q, want none", origin, got)
		}
		if h.Get("Vary") == "" {
			t.Errorf("origin %q: the answer must say it varies by origin", origin)
		}
	}
}
