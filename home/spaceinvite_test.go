package main

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"
)

// 🤖 Space invites: the signed code, and the gate it opens in createSpaceHandler.

func testSpaceInviteSigner(t *testing.T) *spaceInviteSigner {
	t.Helper()
	s, err := newSpaceInviteSigner(base64.StdEncoding.EncodeToString([]byte("0123456789abcdef0123456789abcdef")))
	if err != nil || s == nil {
		t.Fatalf("signer: %v", err)
	}
	return s
}

func TestSpaceInviteMintVerify(t *testing.T) {
	s := testSpaceInviteSigner(t)
	now := time.Unix(1_800_000_000, 0)
	code, err := s.mint(now.Add(time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	if len(code) > 64 {
		t.Errorf("code is %d chars — keep links short", len(code))
	}
	nonce, _, _, err := s.verify(code, now)
	if err != nil || nonce == "" {
		t.Fatalf("verify: %q %v", nonce, err)
	}
	other, _ := s.mint(now.Add(time.Hour))
	if n2, _, _, _ := s.verify(other, now); n2 == nonce {
		t.Error("two invites share a nonce")
	}
	if _, _, _, err := s.verify(code, now.Add(2*time.Hour)); err != errSpaceInviteExpired {
		t.Errorf("past expiry: %v", err)
	}
	// Any tampering (payload or mac) fails closed.
	head, tail, _ := strings.Cut(code, ".")
	flip := func(s string, i int) string {
		c := byte('A')
		if s[i] == 'A' {
			c = 'B'
		}
		return s[:i] + string(c) + s[i+1:]
	}
	for _, bad := range []string{flip(head, 3) + "." + tail, head + "." + flip(tail, 3), head, "", "x.y"} {
		if _, _, _, err := s.verify(bad, now); err == nil {
			t.Errorf("tampered %q verified", bad)
		}
	}
	// A different key's code is just invalid.
	other2, _ := newSpaceInviteSigner(base64.StdEncoding.EncodeToString([]byte("ffffffffffffffffffffffffffffffff")))
	if _, _, _, err := other2.verify(code, now); err == nil {
		t.Error("another key's signer accepted the code")
	}
	var nilSigner *spaceInviteSigner
	if _, _, _, err := nilSigner.verify(code, now); err == nil {
		t.Error("feature off: every invite must be invalid")
	}
	if s, err := newSpaceInviteSigner(""); s != nil || err != nil {
		t.Error("empty key = feature off, no error")
	}
	if _, err := newSpaceInviteSigner("dG9vc2hvcnQ="); err == nil {
		t.Error("a short key must be refused")
	}
}

func TestCreateSpaceWithSpaceInvite(t *testing.T) {
	ts, s := newTestServer(t)
	s.spaceInvites = testSpaceInviteSigner(t)
	cloud, _, capturedBody := fakeCloud(t, http.StatusCreated, map[string]any{
		"host": "h.example.com", "url": "https://h.example.com",
		"setup_link": "https://h.example.com/join/setup#S",
	})
	s.cloud = newCloudProvisioner(cloud.URL, "caller-token")
	code, _ := s.spaceInvites.mint(time.Now().Add(time.Hour))

	maya, mayaTok := seedUser(t, s) // no space yet
	_, samTok := seedUser(t, s)     // no space either

	body := func(code string) string { b, _ := json.Marshal(map[string]string{"invite": code}); return string(b) }
	errOf := func(resp *http.Response) string {
		var m map[string]any
		json.NewDecoder(resp.Body).Decode(&m)
		e, _ := m["error"].(string)
		return e
	}

	// No invite → still gated.
	if resp := postSpacesJSON(t, ts, mayaTok, `{}`); resp.StatusCode != http.StatusForbidden || errOf(resp) != "not_eligible" {
		t.Fatalf("no invite: %d", resp.StatusCode)
	}
	// A bad invite → invite_invalid, provisioner untouched.
	if resp := postSpacesJSON(t, ts, mayaTok, body("nope.nope")); resp.StatusCode != http.StatusForbidden || errOf(resp) != "invite_invalid" {
		t.Fatalf("bad invite: %d", resp.StatusCode)
	}
	if len(*capturedBody) != 0 {
		t.Fatal("the provisioner was called for a refused create")
	}
	// A good invite opens the door for Maya…
	if resp := postSpacesJSON(t, ts, mayaTok, body(code)); resp.StatusCode != http.StatusCreated {
		t.Fatalf("invited create = %d, want 201", resp.StatusCode)
	}
	var sent map[string]string
	json.Unmarshal(*capturedBody, &sent)
	if sent["requester"] != maya || sent["invite"] != "" {
		t.Errorf("the invite must stay at home: cloud saw %v", sent)
	}
	// …and, still without a saved space (say the vault save raced), Maya can
	// retry with it — the invite is hers now.
	if resp := postSpacesJSON(t, ts, mayaTok, body(code)); resp.StatusCode != http.StatusCreated {
		t.Fatalf("Maya's retry = %d, want 201", resp.StatusCode)
	}
	// Sam can't reuse it.
	if resp := postSpacesJSON(t, ts, samTok, body(code)); resp.StatusCode != http.StatusForbidden || errOf(resp) != "invite_invalid" {
		t.Fatalf("someone else's invite = %d", resp.StatusCode)
	}
}

func TestSpaceInviteCheckAndPage(t *testing.T) {
	ts, s := newTestServer(t)
	get := func(path string) (int, map[string]any) {
		resp, err := http.Get(ts.URL + path)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var m map[string]any
		json.NewDecoder(resp.Body).Decode(&m)
		return resp.StatusCode, m
	}
	// Feature off: not an error, just unavailable.
	if _, m := get("/api/space-invites/abc.def"); m["ok"] != false || m["reason"] != "unavailable" {
		t.Errorf("off: %v", m)
	}
	s.spaceInvites = testSpaceInviteSigner(t)
	cloud, _, _ := fakeCloud(t, http.StatusCreated, map[string]any{})
	s.cloud = newCloudProvisioner(cloud.URL, "caller-token")
	good, _ := s.spaceInvites.mint(time.Now().Add(time.Hour))
	old, _ := s.spaceInvites.mint(time.Now().Add(-time.Hour))
	if _, m := get("/api/space-invites/" + good); m["ok"] != true {
		t.Errorf("good: %v", m)
	}
	if _, m := get("/api/space-invites/" + old); m["ok"] != false || m["reason"] != "expired" {
		t.Errorf("expired: %v", m)
	}
	if _, m := get("/api/space-invites/garbage"); m["ok"] != false || m["reason"] != "invalid" {
		t.Errorf("garbage: %v", m)
	}
	// The landing page is the home page.
	resp, err := http.Get(ts.URL + "/s/" + good)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.HasPrefix(resp.Header.Get("Content-Type"), "text/html") {
		t.Errorf("/s/<code> = %d %s", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
}

// 🤖 A shared invite ("side door", -uses N): the count is signed in, a v1
// code still reads as one use, and N accounts each get exactly one seat.
func TestSharedSpaceInvite(t *testing.T) {
	s := testSpaceInviteSigner(t)
	now := time.Now()
	one, _ := s.mint(now.Add(time.Hour))
	if _, _, uses, err := s.verify(one, now); err != nil || uses != 1 {
		t.Fatalf("single-use code: uses=%d err=%v", uses, err)
	}
	three, err := s.mintUses(now.Add(time.Hour), 3)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, uses, err := s.verify(three, now); err != nil || uses != 3 {
		t.Fatalf("shared code: uses=%d err=%v", uses, err)
	}
	if _, err := s.mintUses(now, 0); err == nil {
		t.Error("0 uses minted")
	}
	if _, err := s.mintUses(now, spaceInviteMaxUses+1); err == nil {
		t.Error("over the cap minted")
	}
	// Raising the count breaks the signature.
	head, tail, _ := strings.Cut(three, ".")
	p, _ := base64.RawURLEncoding.DecodeString(head)
	p[5] = 40
	if _, _, _, err := s.verify(base64.RawURLEncoding.EncodeToString(p)+"."+tail, now); err == nil {
		t.Error("a raised use count verified")
	}

	ts, srv := newTestServer(t)
	srv.spaceInvites = s
	cloud, _, _ := fakeCloud(t, http.StatusCreated, map[string]any{
		"host": "h.example.com", "url": "https://h.example.com",
		"setup_link": "https://h.example.com/join/setup#S",
	})
	srv.cloud = newCloudProvisioner(cloud.URL, "caller-token")
	two, _ := s.mintUses(time.Now().Add(time.Hour), 2)
	body, _ := json.Marshal(map[string]string{"invite": two})
	_, aTok := seedUser(t, srv)
	_, bTok := seedUser(t, srv)
	_, cTok := seedUser(t, srv)
	for _, step := range []struct {
		who  string
		tok  string
		want int
	}{
		{"first", aTok, http.StatusCreated},
		{"first again", aTok, http.StatusCreated}, // a retry keeps its seat
		{"second", bTok, http.StatusCreated},
		{"second again", bTok, http.StatusCreated},
		{"third", cTok, http.StatusForbidden}, // both seats taken
		{"first, after it filled", aTok, http.StatusCreated},
	} {
		if resp := postSpacesJSON(t, ts, step.tok, string(body)); resp.StatusCode != step.want {
			t.Fatalf("%s: %d, want %d", step.who, resp.StatusCode, step.want)
		}
	}
}
