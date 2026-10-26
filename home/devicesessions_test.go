package main

// 🤖 Device sessions (devicesessions.go): binding, revocation, and the
// "removed" signal a revoked device hears on its next call.

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"testing"
)

func enc64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func rand32(t *testing.T) []byte {
	t.Helper()
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return b
}

func postJSON(t *testing.T, url, token string, v any) *http.Response {
	t.Helper()
	body, _ := json.Marshal(v)
	return do(t, "POST", url, token, map[string]string{"Content-Type": "application/json"}, body)
}

func TestDeviceSessionBindAndRevoke(t *testing.T) {
	ts, s := newTestServer(t)
	uid, remover := seedUser(t, s)
	removed, _ := s.store.createLinkToken(uid)   // the device being removed…
	removed2, _ := s.store.createLinkToken(uid)  // …signed in twice
	bystander, _ := s.store.createLinkToken(uid) // another device, unaffected
	key := rand32(t)
	tag := deviceTagFor(key)

	// Auth: no token / bad token → 401, and neither carries "removed".
	for _, tok := range []string{"", "nope"} {
		for _, path := range []string{"/api/device-session", "/api/device-session/revoke"} {
			res := postJSON(t, ts.URL+path, tok, map[string]string{"tag": tag, "key": enc64(key)})
			if res.StatusCode != 401 || res.Header.Get(sessionRemovedHeader) != "" {
				t.Fatalf("%s with %q: want plain 401, got %d %q", path, tok, res.StatusCode, res.Header.Get(sessionRemovedHeader))
			}
		}
	}
	// Malformed values → 400.
	if res := postJSON(t, ts.URL+"/api/device-session", removed, map[string]string{"tag": "short"}); res.StatusCode != 400 {
		t.Fatalf("bad tag: want 400, got %d", res.StatusCode)
	}
	if res := postJSON(t, ts.URL+"/api/device-session/revoke", remover, map[string]string{"key": enc64([]byte("short"))}); res.StatusCode != 400 {
		t.Fatalf("bad key: want 400, got %d", res.StatusCode)
	}

	for _, tok := range []string{removed, removed2} {
		if res := postJSON(t, ts.URL+"/api/device-session", tok, map[string]string{"tag": tag}); res.StatusCode != 204 {
			t.Fatalf("bind: want 204, got %d", res.StatusCode)
		}
	}
	// The bystander binds its own, different tag.
	postJSON(t, ts.URL+"/api/device-session", bystander, map[string]string{"tag": deviceTagFor(rand32(t))})

	// Presenting the TAG (what the server stores) instead of the key derived
	// with the DEK revokes nothing: the tag hashes to a different tag.
	tagBytes, _ := base64.RawURLEncoding.DecodeString(tag)
	res := postJSON(t, ts.URL+"/api/device-session/revoke", remover, map[string]string{"key": enc64(tagBytes)})
	var out struct{ Revoked int }
	json.NewDecoder(res.Body).Decode(&out)
	if res.StatusCode != 200 || out.Revoked != 0 {
		t.Fatalf("revoke by tag: want 0 revoked, got %d %+v", res.StatusCode, out)
	}

	res = postJSON(t, ts.URL+"/api/device-session/revoke", remover, map[string]string{"key": enc64(key)})
	json.NewDecoder(res.Body).Decode(&out)
	if res.StatusCode != 200 || out.Revoked != 2 {
		t.Fatalf("revoke: want 2 revoked, got %d %+v", res.StatusCode, out)
	}

	// The removed device's next call — any authenticated route — is a 401
	// carrying the removed signal.
	for _, path := range []string{"/api/blob", "/api/devices", "/api/approvals", "/api/anchors"} {
		res := do(t, "GET", ts.URL+path, removed, nil, nil)
		if res.StatusCode != 401 || res.Header.Get(sessionRemovedHeader) != "removed" {
			t.Fatalf("GET %s as removed: want 401 + removed, got %d %q", path, res.StatusCode, res.Header.Get(sessionRemovedHeader))
		}
	}
	if res := do(t, "PUT", ts.URL+"/api/blob", removed2, map[string]string{"If-Match": `"0"`}, []byte("x")); res.StatusCode != 401 || res.Header.Get(sessionRemovedHeader) != "removed" {
		t.Fatalf("PUT as removed: want 401 + removed, got %d", res.StatusCode)
	}
	// Everyone else keeps working, with no signal.
	for _, tok := range []string{remover, bystander} {
		if res := do(t, "GET", ts.URL+"/api/devices", tok, nil, nil); res.StatusCode != 200 || res.Header.Get(sessionRemovedHeader) != "" {
			t.Fatalf("other device: want 200, got %d", res.StatusCode)
		}
	}
}

// Revocation is scoped to the caller's account: another account presenting
// the same key signs nobody out.
func TestDeviceSessionRevokeIsPerAccount(t *testing.T) {
	ts, s := newTestServer(t)
	_, mine := seedUser(t, s)
	_, theirs := seedUser(t, s)
	key := rand32(t)
	postJSON(t, ts.URL+"/api/device-session", mine, map[string]string{"tag": deviceTagFor(key)})
	res := postJSON(t, ts.URL+"/api/device-session/revoke", theirs, map[string]string{"key": enc64(key)})
	var out struct{ Revoked int }
	json.NewDecoder(res.Body).Decode(&out)
	if res.StatusCode != 200 || out.Revoked != 0 {
		t.Fatalf("cross-account revoke: want 0, got %d %+v", res.StatusCode, out)
	}
	if res := do(t, "GET", ts.URL+"/api/devices", mine, nil, nil); res.StatusCode != 200 {
		t.Fatalf("victim signed out by another account: %d", res.StatusCode)
	}
}

// A revoked device can't keep polling the approval relay on a cached
// identity: revocation clears the relay's auth cache.
func TestDeviceSessionRevokeClearsApprovalCache(t *testing.T) {
	ts, s := newTestServer(t)
	uid, remover := seedUser(t, s)
	removed, _ := s.store.createLinkToken(uid)
	key := rand32(t)
	postJSON(t, ts.URL+"/api/device-session", removed, map[string]string{"tag": deviceTagFor(key)})
	if res := do(t, "GET", ts.URL+"/api/approvals", removed, nil, nil); res.StatusCode != 200 {
		t.Fatalf("poll before: %d", res.StatusCode) // warms the cache
	}
	postJSON(t, ts.URL+"/api/device-session/revoke", remover, map[string]string{"key": enc64(key)})
	if res := do(t, "GET", ts.URL+"/api/approvals", removed, nil, nil); res.StatusCode != 401 {
		t.Fatalf("poll after revoke: want 401, got %d", res.StatusCode)
	}
}

// The derivation matches the shared vector the web and the natives read.
func TestDeviceSessionVector(t *testing.T) {
	raw, err := os.ReadFile("test/device-removal.vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Session struct {
			DekRaw, DeviceID, RevokeKey, Tag string
		} `json:"session"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	dek, _ := base64.RawURLEncoding.DecodeString(v.Session.DekRaw)
	h := sha256.New()
	h.Write([]byte("eleven-home-device-revoke-v1"))
	h.Write(dek)
	h.Write([]byte(v.Session.DeviceID))
	key := h.Sum(nil)
	if enc64(key) != v.Session.RevokeKey {
		t.Fatalf("revokeKey: got %s want %s", enc64(key), v.Session.RevokeKey)
	}
	if got := deviceTagFor(key); got != v.Session.Tag {
		t.Fatalf("tag: got %s want %s", got, v.Session.Tag)
	}
}
