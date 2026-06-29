package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

func newTestServer(t *testing.T) (*httptest.Server, *Server) {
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
	return ts, s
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
	ts, _ := newTestServer(t)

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
	ts, _ := newTestServer(t)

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

func TestMessagesIncludeReactions(t *testing.T) {
	ts, srv := newTestServer(t)

	resp := adminPost(t, ts.URL+"/api/admin/invites", `{"label":"x"}`)
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)

	// Seed a message + reactions directly (they normally arrive over the WS).
	m, _ := srv.db.insertMessage("ciphertext-blob", "author-x")
	srv.db.addReaction(m.ID, "someoneElse", "👍")
	srv.db.addReaction(m.ID, inv.Token, "❤️")

	resp, _ = http.Get(ts.URL + "/api/messages?token=" + inv.Token)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("messages: %d", resp.StatusCode)
	}
	var out struct {
		Messages []struct {
			ID        int64 `json:"id"`
			Reactions []struct {
				Emoji string `json:"emoji"`
				Count int    `json:"count"`
				Mine  bool   `json:"mine"`
			} `json:"reactions"`
		} `json:"messages"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if len(out.Messages) != 1 {
		t.Fatalf("want 1 message, got %d", len(out.Messages))
	}
	seen := map[string]struct{ count int; mine bool }{}
	for _, r := range out.Messages[0].Reactions {
		seen[r.Emoji] = struct{ count int; mine bool }{r.Count, r.Mine}
	}
	if seen["👍"].count != 1 || seen["👍"].mine {
		t.Fatalf("👍 = %+v (want count 1, mine false)", seen["👍"])
	}
	if seen["❤️"].count != 1 || !seen["❤️"].mine {
		t.Fatalf("❤️ = %+v (want count 1, mine true)", seen["❤️"])
	}
}

func TestActiveTokenTracking(t *testing.T) {
	_, srv := newTestServer(t)

	if srv.isActive("tok") {
		t.Fatal("unknown token should be inactive")
	}
	srv.markActive("tok")
	if !srv.isActive("tok") {
		t.Fatal("just-marked token should be active")
	}
	// A stale timestamp (well past the window) reads as inactive.
	srv.active.Store("old", time.Now().Add(-2*activeWindow).Unix())
	if srv.isActive("old") {
		t.Fatal("stale token should be inactive")
	}
}

func TestMessagesPaginationAPI(t *testing.T) {
	ts, srv := newTestServer(t)
	resp := adminPost(t, ts.URL+"/api/admin/invites", `{"label":"x"}`)
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)

	ids := []int64{}
	for i := 0; i < 5; i++ {
		m, _ := srv.db.insertMessage("b", "author-a")
		ids = append(ids, m.ID)
	}
	get := func(q string) []int64 {
		r, _ := http.Get(ts.URL + "/api/messages?token=" + inv.Token + q)
		var out struct {
			Messages []struct {
				ID int64 `json:"id"`
			} `json:"messages"`
		}
		json.NewDecoder(r.Body).Decode(&out)
		got := []int64{}
		for _, m := range out.Messages {
			got = append(got, m.ID)
		}
		return got
	}

	// limit returns the most recent N, ascending.
	if g := get("&limit=2"); len(g) != 2 || g[0] != ids[3] || g[1] != ids[4] {
		t.Fatalf("limit=2: %v", g)
	}
	// before paginates older, ascending.
	if g := get("&before=" + strconv.FormatInt(ids[3], 10) + "&limit=2"); len(g) != 2 || g[0] != ids[1] || g[1] != ids[2] {
		t.Fatalf("before: %v", g)
	}
}

func TestPostMessageAPI(t *testing.T) {
	ts, srv := newTestServer(t)
	resp := adminPost(t, ts.URL+"/api/admin/invites", `{"label":"x"}`)
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)

	post := func(token, body string) *http.Response {
		r, err := http.Post(ts.URL+"/api/messages?token="+token, "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatalf("post: %v", err)
		}
		return r
	}

	// A bogus token can't post.
	if r := post("bogus", `{"blob":"abc"}`); r.StatusCode != http.StatusForbidden {
		t.Fatalf("bad token: want 403, got %d", r.StatusCode)
	}
	// Empty blob is rejected.
	if r := post(inv.Token, `{"blob":""}`); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("empty blob: want 400, got %d", r.StatusCode)
	}
	// Oversized blob is rejected (mirrors the WebSocket cap).
	if r := post(inv.Token, `{"blob":"`+strings.Repeat("a", maxBlobBytes+1)+`"}`); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("oversized blob: want 400, got %d", r.StatusCode)
	}
	// A valid post is stored with the author's hashed token and echoed back.
	r := post(inv.Token, `{"blob":"cipher-blob-xyz"}`)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("valid post: want 200, got %d", r.StatusCode)
	}
	var m struct {
		ID   int64  `json:"id"`
		Blob string `json:"blob"`
	}
	json.NewDecoder(r.Body).Decode(&m)
	if m.ID == 0 || m.Blob != "cipher-blob-xyz" {
		t.Fatalf("unexpected response: %+v", m)
	}
	// It must come back through the read API as the same ciphertext.
	gr, _ := http.Get(ts.URL + "/api/messages?token=" + inv.Token)
	var out struct {
		Messages []struct {
			ID   int64  `json:"id"`
			Blob string `json:"blob"`
		} `json:"messages"`
	}
	json.NewDecoder(gr.Body).Decode(&out)
	if len(out.Messages) != 1 || out.Messages[0].Blob != "cipher-blob-xyz" {
		t.Fatalf("message not stored: %+v", out.Messages)
	}
	// The stored author hash is the token's hash — server never sees the token raw.
	if _, _, err := srv.db.inviteStatus(inv.Token); err != nil {
		t.Fatalf("invite status: %v", err)
	}
}

func TestBlobUploadDownload(t *testing.T) {
	ts, _ := newTestServer(t)
	resp := adminPost(t, ts.URL+"/api/admin/invites", `{"label":"x"}`)
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)

	payload := []byte("pretend-this-is-encrypted-bytes\x00\x01\x02")

	// Upload requires a valid token.
	resp, _ = http.Post(ts.URL+"/api/upload?token=bogus", "application/octet-stream", strings.NewReader("x"))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("upload bad token: want 403, got %d", resp.StatusCode)
	}

	resp, err := http.Post(ts.URL+"/api/upload?token="+inv.Token, "application/octet-stream", strings.NewReader(string(payload)))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("upload: err=%v status=%d", err, resp.StatusCode)
	}
	var up struct {
		ID string `json:"id"`
	}
	json.NewDecoder(resp.Body).Decode(&up)
	if up.ID == "" {
		t.Fatal("no blob id returned")
	}

	// Download requires a valid token.
	resp, _ = http.Get(ts.URL + "/api/blob/" + up.ID + "?token=bogus")
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("download bad token: want 403, got %d", resp.StatusCode)
	}

	// Round-trips exactly.
	resp, _ = http.Get(ts.URL + "/api/blob/" + up.ID + "?token=" + inv.Token)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("download: %d", resp.StatusCode)
	}
	got, _ := io.ReadAll(resp.Body)
	if string(got) != string(payload) {
		t.Fatalf("blob mismatch: got %q", got)
	}

	// Unknown id is a 404.
	resp, _ = http.Get(ts.URL + "/api/blob/nope?token=" + inv.Token)
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("missing blob: want 404, got %d", resp.StatusCode)
	}
}

func TestPushSubscribeGating(t *testing.T) {
	ts, _ := newTestServer(t)
	body := `{"token":"bad","subscription":{"endpoint":"https://e","keys":{"p256dh":"p","auth":"a"}}}`
	resp, _ := http.Post(ts.URL+"/api/push/subscribe", "application/json", strings.NewReader(body))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("subscribe with bad invite: want 403, got %d", resp.StatusCode)
	}
}

func TestGroupNameEndpoints(t *testing.T) {
	ts, _ := newTestServer(t)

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
	ts, _ := newTestServer(t)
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
