package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func newTestServer(t *testing.T) *httptest.Server {
	t.Helper()
	db, err := openDB(t.TempDir() + "/test.db")
	if err != nil {
		t.Fatalf("openDB: %v", err)
	}
	db.ensureAdminToken("admintok")
	pub, priv, _ := db.ensureVAPID()
	pages, err := loadPages()
	if err != nil {
		t.Fatalf("loadPages: %v", err)
	}
	hub := newHub()
	go hub.run()
	s := &Server{db: db, hub: hub, pages: pages, vapidPub: pub, vapidPriv: priv}
	ts := httptest.NewServer(s.handler())
	t.Cleanup(ts.Close)
	return ts
}

// adminPost issues a POST with the admin bearer token.
func adminPost(t *testing.T, url, body string) *http.Response {
	t.Helper()
	req, _ := http.NewRequest("POST", url, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer admintok")
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	return resp
}

func TestAdminAuthGating(t *testing.T) {
	ts := newTestServer(t)

	resp, _ := http.Post(ts.URL+"/api/admin/invites", "application/json", strings.NewReader(`{"label":"x"}`))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no auth: want 401, got %d", resp.StatusCode)
	}

	req, _ := http.NewRequest("POST", ts.URL+"/api/admin/invites", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer wrong")
	resp, _ = http.DefaultClient.Do(req)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("wrong auth: want 401, got %d", resp.StatusCode)
	}
}

func TestInviteAndMessagesFlow(t *testing.T) {
	ts := newTestServer(t)

	resp := adminPost(t, ts.URL+"/api/admin/invites", `{"label":"Sophie"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("create invite: %d", resp.StatusCode)
	}
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)
	if inv.Token == "" {
		t.Fatal("no token returned")
	}

	// Invite info exposes the label (for screen-name pre-fill).
	resp, _ = http.Get(ts.URL + "/api/invite/" + inv.Token)
	var info struct {
		Ok    bool   `json:"ok"`
		Label string `json:"label"`
	}
	json.NewDecoder(resp.Body).Decode(&info)
	if !info.Ok || info.Label != "Sophie" {
		t.Fatalf("invite info: %+v", info)
	}

	// Messages need a valid, non-revoked token.
	resp, _ = http.Get(ts.URL + "/api/messages?token=bogus")
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("messages bad token: want 403, got %d", resp.StatusCode)
	}
	resp, _ = http.Get(ts.URL + "/api/messages?token=" + inv.Token)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("messages good token: want 200, got %d", resp.StatusCode)
	}
}

func TestPushSubscribeGating(t *testing.T) {
	ts := newTestServer(t)
	body := `{"token":"bad","subscription":{"endpoint":"https://e","keys":{"p256dh":"p","auth":"a"}}}`
	resp, _ := http.Post(ts.URL+"/api/push/subscribe", "application/json", strings.NewReader(body))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("subscribe with bad invite: want 403, got %d", resp.StatusCode)
	}
}

func TestGroupNameEndpoints(t *testing.T) {
	ts := newTestServer(t)

	resp, _ := http.Get(ts.URL + "/api/group")
	var g struct{ Name string }
	json.NewDecoder(resp.Body).Decode(&g)
	if g.Name != defaultGroupName {
		t.Fatalf("default name = %q", g.Name)
	}

	// Setting requires admin.
	resp, _ = http.Post(ts.URL+"/api/admin/group", "application/json", strings.NewReader(`{"name":"Fam"}`))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("set without auth: want 401, got %d", resp.StatusCode)
	}
	resp = adminPost(t, ts.URL+"/api/admin/group", `{"name":"Fam"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("set name: %d", resp.StatusCode)
	}

	// Reflected in the page title and the manifest.
	resp, _ = http.Get(ts.URL + "/")
	body, _ := io.ReadAll(resp.Body)
	if !strings.Contains(string(body), "<title>Fam</title>") {
		t.Fatal("group name not injected into page title")
	}
	resp, _ = http.Get(ts.URL + "/manifest.webmanifest")
	var m struct{ Name string }
	json.NewDecoder(resp.Body).Decode(&m)
	if m.Name != "Fam" {
		t.Fatalf("manifest name = %q", m.Name)
	}
}

func TestGroupNameEscapedInHTML(t *testing.T) {
	ts := newTestServer(t)
	adminPost(t, ts.URL+"/api/admin/group", `{"name":"<script>x</script>"}`)
	resp, _ := http.Get(ts.URL + "/")
	body, _ := io.ReadAll(resp.Body)
	if strings.Contains(string(body), "<script>x</script>") {
		t.Fatal("group name not HTML-escaped (XSS risk)")
	}
	if !strings.Contains(string(body), "&lt;script&gt;") {
		t.Fatal("expected escaped group name in page")
	}
}
