package main

// 🤖 Tests for the request-invite door (requestinvite.go), with correomona
// stubbed by an httptest server.

import (
	"bytes"
	"encoding/json"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const testInviteKey = "test-intake-key-do-not-log"

// stubCorreomona answers /api/intake with handle and counts the calls.
func stubCorreomona(t *testing.T, handle func(w http.ResponseWriter, r *http.Request, base string)) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var calls atomic.Int32
	var cm *httptest.Server
	cm = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		handle(w, r, cm.URL)
	}))
	t.Cleanup(cm.Close)
	return cm, &calls
}

// inviteServer is a home test server with the invite list pointed at cm.
func inviteServer(t *testing.T, cmURL string) *httptest.Server {
	t.Helper()
	ts, s := newTestServer(t)
	list, err := newCorreomonaIntake(cmURL, testInviteKey, "", "", "")
	if err != nil {
		t.Fatalf("newCorreomonaIntake: %v", err)
	}
	list.retryWait = time.Millisecond
	s.inviteList = list
	return ts
}

// postInvite submits the form without following the redirect.
func postInvite(t *testing.T, ts *httptest.Server, form url.Values) *http.Response {
	t.Helper()
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, err := client.PostForm(ts.URL+"/api/request-invite", form)
	if err != nil {
		t.Fatalf("post: %v", err)
	}
	res.Body.Close()
	return res
}

// captureLog collects the standard logger's output for the test.
func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	prev := log.Writer()
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(prev) })
	return &buf
}

func TestRequestInviteHappyPath(t *testing.T) {
	logs := captureLog(t)
	var got map[string]string
	cm, calls := stubCorreomona(t, func(w http.ResponseWriter, r *http.Request, base string) {
		if r.URL.Path != "/api/intake" || r.Method != http.MethodPost {
			t.Errorf("intake hit %s %s", r.Method, r.URL.Path)
		}
		if r.Header.Get("Authorization") != "Bearer "+testInviteKey {
			t.Errorf("Authorization = %q", r.Header.Get("Authorization"))
		}
		json.NewDecoder(r.Body).Decode(&got)
		writeJSON(w, http.StatusOK, map[string]string{"url": base + "/join/nonce123"})
	})
	ts := inviteServer(t, cm.URL)
	res := postInvite(t, ts, url.Values{
		"email": {" someone@example.com "}, "name": {"Sam\x07 Jones"}, "kind": {"Community"}, "website": {""},
	})
	if res.StatusCode != http.StatusSeeOther || res.Header.Get("Location") != cm.URL+"/join/nonce123" {
		t.Fatalf("got %d → %q, want 303 to the join page", res.StatusCode, res.Header.Get("Location"))
	}
	if calls.Load() != 1 {
		t.Fatalf("intake calls = %d, want 1", calls.Load())
	}
	want := map[string]string{
		"source": defaultInviteSource, "email": "someone@example.com", "name": "Sam Jones",
		"segment": "community", "return_url": defaultInviteReturnURL,
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("intake %s = %q, want %q", k, got[k], v)
		}
	}
	if strings.Contains(logs.String(), "someone@example.com") || strings.Contains(logs.String(), testInviteKey) {
		t.Errorf("log leaked the address or key:\n%s", logs.String())
	}
}

func TestRequestInviteHoneypotSkipsIntake(t *testing.T) {
	cm, calls := stubCorreomona(t, func(w http.ResponseWriter, r *http.Request, base string) {
		writeJSON(w, http.StatusOK, map[string]string{"url": base + "/join/x"})
	})
	ts := inviteServer(t, cm.URL)
	res := postInvite(t, ts, url.Values{"email": {"bot@example.com"}, "website": {"http://spam.example"}})
	if res.StatusCode != http.StatusSeeOther || res.Header.Get("Location") != defaultInviteSorryURL {
		t.Fatalf("got %d → %q, want 303 to the sorry page", res.StatusCode, res.Header.Get("Location"))
	}
	if calls.Load() != 0 {
		t.Fatalf("honeypot reached correomona (%d calls)", calls.Load())
	}
}

func TestRequestInviteBadAddressSkipsIntake(t *testing.T) {
	cm, calls := stubCorreomona(t, func(w http.ResponseWriter, r *http.Request, base string) {
		writeJSON(w, http.StatusOK, map[string]string{"url": base + "/join/x"})
	})
	ts := inviteServer(t, cm.URL)
	for _, addr := range []string{"", "not-an-address", "Sam <sam@example.com>", "a@b, c@d.com", "x@localhost"} {
		res := postInvite(t, ts, url.Values{"email": {addr}})
		if res.Header.Get("Location") != defaultInviteSorryURL {
			t.Errorf("%q → %q, want the sorry page", addr, res.Header.Get("Location"))
		}
	}
	if calls.Load() != 0 {
		t.Fatalf("bad addresses reached correomona (%d calls)", calls.Load())
	}
}

func TestRequestInviteRefusedIsSorry(t *testing.T) {
	logs := captureLog(t)
	cm, calls := stubCorreomona(t, func(w http.ResponseWriter, r *http.Request, base string) {
		http.Error(w, "nope", http.StatusUnauthorized)
	})
	ts := inviteServer(t, cm.URL)
	res := postInvite(t, ts, url.Values{"email": {"someone@example.com"}})
	if res.StatusCode != http.StatusSeeOther || res.Header.Get("Location") != defaultInviteSorryURL {
		t.Fatalf("got %d → %q, want 303 to the sorry page", res.StatusCode, res.Header.Get("Location"))
	}
	if calls.Load() != 1 {
		t.Fatalf("a 401 was retried (%d calls)", calls.Load())
	}
	if strings.Contains(logs.String(), "someone@example.com") || strings.Contains(logs.String(), testInviteKey) {
		t.Errorf("log leaked the address or key:\n%s", logs.String())
	}
}

func TestRequestInviteRetriesThenSorry(t *testing.T) {
	cm, calls := stubCorreomona(t, func(w http.ResponseWriter, r *http.Request, base string) {
		http.Error(w, "down", http.StatusBadGateway)
	})
	ts := inviteServer(t, cm.URL)
	res := postInvite(t, ts, url.Values{"email": {"someone@example.com"}})
	if res.Header.Get("Location") != defaultInviteSorryURL {
		t.Fatalf("→ %q, want the sorry page", res.Header.Get("Location"))
	}
	if calls.Load() != 3 {
		t.Fatalf("intake calls = %d, want 3 (one try + two retries)", calls.Load())
	}
}

func TestRequestInviteForeignJoinURLIsSorry(t *testing.T) {
	cm, _ := stubCorreomona(t, func(w http.ResponseWriter, r *http.Request, base string) {
		writeJSON(w, http.StatusOK, map[string]string{"url": "https://evil.example/join/x"})
	})
	ts := inviteServer(t, cm.URL)
	res := postInvite(t, ts, url.Values{"email": {"someone@example.com"}})
	if res.Header.Get("Location") != defaultInviteSorryURL {
		t.Fatalf("→ %q, want the sorry page", res.Header.Get("Location"))
	}
}

func TestRequestInviteOffIs404(t *testing.T) {
	ts, _ := newTestServer(t)
	res := postInvite(t, ts, url.Values{"email": {"someone@example.com"}})
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404 with the feature off", res.StatusCode)
	}
}

func TestRequestInviteConfigPairing(t *testing.T) {
	if c, err := newCorreomonaIntake("", "", "", "", ""); c != nil || err != nil {
		t.Errorf("both empty = (%v, %v), want off", c, err)
	}
	if _, err := newCorreomonaIntake("https://lists.example", "", "", "", ""); err == nil {
		t.Error("URL without key accepted")
	}
	if _, err := newCorreomonaIntake("", "k", "", "", ""); err == nil {
		t.Error("key without URL accepted")
	}
	if _, err := newCorreomonaIntake("http://lists.example", "k", "", "", ""); err == nil {
		t.Error("plain-http remote URL accepted")
	}
}
