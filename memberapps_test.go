package main

// Tests for the member-app surface (memberapps.go): the token-gated deploy
// API and its author/admin gates, and the sandbox frame page whose headers
// ARE the security boundary for member-app code.

import (
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
)

func TestMemberAppsCRUDAndGates(t *testing.T) {
	ts, s := newTestServer(t)
	tok1, uid1, _ := joinedMember(t, s, "Ana")
	tok2, _, _ := joinedMember(t, s, "Bo")

	// Listing is member-gated.
	if r, _ := http.Get(ts.URL + "/api/member-apps?token=bogus"); r.StatusCode != http.StatusForbidden {
		t.Fatalf("bogus list: want 403, got %d", r.StatusCode)
	}
	r, _ := http.Get(ts.URL + "/api/member-apps?token=" + tok1)
	var list struct{ Apps []MemberApp }
	decodeJSON(t, r, &list)
	if len(list.Apps) != 0 {
		t.Fatalf("fresh instance should list no member apps, got %d", len(list.Apps))
	}

	// Deploy: id shape and token are enforced.
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/UPPER", fmt.Sprintf(`{"token":"%s","blob":"x"}`, tok1)); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("bad id: want 400, got %d", r.StatusCode)
	}
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-abc123", `{"token":"bogus","blob":"x"}`); r.StatusCode != http.StatusForbidden {
		t.Fatalf("bad token: want 403, got %d", r.StatusCode)
	}
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-abc123", fmt.Sprintf(`{"token":"%s","blob":""}`, tok1)); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("empty blob: want 400, got %d", r.StatusCode)
	}
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-abc123", fmt.Sprintf(`{"token":"%s","blob":"ciphertext-1"}`, tok1)); r.StatusCode != http.StatusOK {
		t.Fatalf("deploy: want 200, got %d", r.StatusCode)
	}

	// The list returns the blob and the author.
	r, _ = http.Get(ts.URL + "/api/member-apps?token=" + tok2)
	decodeJSON(t, r, &list)
	if len(list.Apps) != 1 || list.Apps[0].Blob != "ciphertext-1" || list.Apps[0].AuthorID != uid1 || list.Apps[0].Version != 1 {
		t.Fatalf("bad list: %+v", list.Apps)
	}

	// Only the author may overwrite; an update bumps version, keeps the author.
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-abc123", fmt.Sprintf(`{"token":"%s","blob":"evil"}`, tok2)); r.StatusCode != http.StatusForbidden {
		t.Fatalf("non-author overwrite: want 403, got %d", r.StatusCode)
	}
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-abc123", fmt.Sprintf(`{"token":"%s","blob":"ciphertext-2"}`, tok1)); r.StatusCode != http.StatusOK {
		t.Fatalf("author update: want 200, got %d", r.StatusCode)
	}
	app, ok, _ := s.db.getMemberApp("app-abc123")
	if !ok || app.Blob != "ciphertext-2" || app.Version != 2 || app.AuthorID != uid1 {
		t.Fatalf("after update: %+v ok=%v", app, ok)
	}

	// Delete: strangers no; the author yes.
	if r := doReq(t, "DELETE", ts.URL+"/api/member-apps/app-abc123?token="+tok2, ""); r.StatusCode != http.StatusForbidden {
		t.Fatalf("non-author delete: want 403, got %d", r.StatusCode)
	}
	if r := doReq(t, "DELETE", ts.URL+"/api/member-apps/app-abc123?token="+tok1, ""); r.StatusCode != http.StatusOK {
		t.Fatalf("author delete: want 200, got %d", r.StatusCode)
	}
	if _, ok, _ := s.db.getMemberApp("app-abc123"); ok {
		t.Fatal("app still present after delete")
	}
}

func TestMemberAppsAdminDelete(t *testing.T) {
	ts, s := newTestServer(t)
	tok1, _, _ := joinedMember(t, s, "Ana")
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-mod-me", fmt.Sprintf(`{"token":"%s","blob":"b"}`, tok1)); r.StatusCode != http.StatusOK {
		t.Fatalf("deploy: %d", r.StatusCode)
	}
	// An admin can pull any member app (moderation), even one they can't read.
	req, _ := http.NewRequest("DELETE", ts.URL+"/api/member-apps/app-mod-me", nil)
	req.Header.Set("Authorization", "Bearer admintok")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("admin delete: want 200, got %d", resp.StatusCode)
	}
	// Deleting a missing app with admin auth is a 404, not a silent 200.
	req, _ = http.NewRequest("DELETE", ts.URL+"/api/member-apps/app-mod-me", nil)
	req.Header.Set("Authorization", "Bearer admintok")
	resp, _ = http.DefaultClient.Do(req)
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("admin delete missing: want 404, got %d", resp.StatusCode)
	}
}

func TestMemberAppsDeployCap(t *testing.T) {
	ts, s := newTestServer(t)
	tok, uid, _ := joinedMember(t, s, "Ana")
	for i := 0; i < maxMemberApps; i++ {
		if err := s.db.putMemberApp(fmt.Sprintf("app-cap-%03d", i), "b", uid); err != nil {
			t.Fatal(err)
		}
	}
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-one-more", fmt.Sprintf(`{"token":"%s","blob":"b"}`, tok)); r.StatusCode != http.StatusForbidden {
		t.Fatalf("over cap: want 403, got %d", r.StatusCode)
	}
	// Updating an existing app is still allowed at the cap.
	if r := doReq(t, "PUT", ts.URL+"/api/member-apps/app-cap-000", fmt.Sprintf(`{"token":"%s","blob":"b2"}`, tok)); r.StatusCode != http.StatusOK {
		t.Fatalf("update at cap: want 200, got %d", r.StatusCode)
	}
}

// TestAppSandboxHeaders pins the sandbox page's containment: the CSP that
// denies the frame all network reach, the eval allowance the runtime needs,
// and the frame-ancestors/XFO pair that lets (only) our own page embed it.
func TestAppSandboxHeaders(t *testing.T) {
	ts, _ := newTestServer(t)
	r, err := http.Get(ts.URL + "/app-sandbox")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Body.Close()
	if r.StatusCode != http.StatusOK {
		t.Fatalf("want 200, got %d", r.StatusCode)
	}
	csp := r.Header.Get("Content-Security-Policy")
	for _, want := range []string{
		"default-src 'none'",
		"connect-src 'none'",
		"'unsafe-eval'",
		"script-src 'nonce-",
		"frame-ancestors 'self'",
		"form-action 'none'",
	} {
		if !strings.Contains(csp, want) {
			t.Errorf("sandbox CSP missing %q: %s", want, csp)
		}
	}
	if xfo := r.Header.Get("X-Frame-Options"); xfo != "SAMEORIGIN" {
		t.Errorf("X-Frame-Options: want SAMEORIGIN (embeddable by our page only), got %q", xfo)
	}
	body, _ := io.ReadAll(r.Body)
	if !strings.Contains(string(body), "lchat-sandbox-ready") {
		t.Error("sandbox page doesn't contain the inlined runtime")
	}
	// The nonce in the CSP must be the one on the script tag.
	nonce := strings.SplitN(strings.SplitN(csp, "'nonce-", 2)[1], "'", 2)[0]
	if !strings.Contains(string(body), `nonce="`+nonce+`"`) {
		t.Error("script tag nonce doesn't match the CSP nonce")
	}
}

// TestSandboxFrameInlinable: the runtime is inlined into a <script> tag, so
// the literal sequence "</script" anywhere in it would terminate the tag
// early and break (or worse, split) the document.
func TestSandboxFrameInlinable(t *testing.T) {
	b, err := webFS.ReadFile("web/static/sandbox-frame.js")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.ToLower(string(b)), "</script") {
		t.Fatal(`sandbox-frame.js contains "</script" — it cannot be safely inlined`)
	}
}

// The chat page must be allowed to embed the sandbox frame (frame-src 'self'),
// and the guide the bot builds against is served.
func TestMemberAppSupportingSurfaces(t *testing.T) {
	ts, _ := newTestServer(t)
	r, _ := http.Get(ts.URL + "/")
	r.Body.Close()
	if csp := r.Header.Get("Content-Security-Policy"); !strings.Contains(csp, "frame-src 'self'") {
		t.Errorf("page CSP must allow same-origin frames for /app-sandbox: %s", csp)
	}
	r, _ = http.Get(ts.URL + "/api/member-app-guide")
	body, _ := io.ReadAll(r.Body)
	r.Body.Close()
	if r.StatusCode != http.StatusOK || !strings.Contains(string(body), "member app") {
		t.Fatalf("member-app guide: status %d", r.StatusCode)
	}
}
