package main

// 🤖 Approval pushes (approvalpush.go): registration auth and validation, a
// fan-out that skips the asking device and other accounts, pruning, expiry,
// the per-account limit, and registrations dying with a revoked session.

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	webpush "github.com/SherClockHolmes/webpush-go"
)

type pushRig struct {
	ts        *httptest.Server
	s         *Server
	mu        sync.Mutex
	apnsHits  []string // device tokens the relay was asked to ping
	webHits   int
	relayGone map[string]bool
}

func (r *pushRig) hits() ([]string, int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.apnsHits...), r.webHits
}

// newPushRig: a home with both transports on — the relay and a browser push
// service are httptest stubs.
func newPushRig(t *testing.T) *pushRig {
	t.Helper()
	ts, s := newTestServer(t)
	rig := &pushRig{ts: ts, s: s, relayGone: map[string]bool{}}
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer relay-token" || r.URL.Path != "/api/push" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		var body struct {
			DeviceToken string `json:"device_token"`
			Approval    bool   `json:"approval"`
			Title       string `json:"title"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		if !body.Approval || body.Title != "" {
			t.Errorf("relay got a non-approval or worded push: %+v", body)
		}
		rig.mu.Lock()
		rig.apnsHits = append(rig.apnsHits, body.DeviceToken)
		gone := rig.relayGone[body.DeviceToken]
		rig.mu.Unlock()
		if gone {
			w.WriteHeader(http.StatusGone)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(relay.Close)
	browser := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		rig.mu.Lock()
		rig.webHits++
		rig.mu.Unlock()
		if strings.HasSuffix(r.URL.Path, "/gone") {
			w.WriteHeader(http.StatusGone)
			return
		}
		w.WriteHeader(http.StatusCreated)
	}))
	t.Cleanup(browser.Close)
	priv, pub, err := webpush.GenerateVAPIDKeys()
	if err != nil {
		t.Fatal(err)
	}
	s.push = newApprovalPush(relay.URL, "relay-token", pub, priv, "")
	s.push.http = browser.Client() // trusts the stub's TLS cert; relay is plain http
	s.push.allowHost = func(string) bool { return true }
	browserURL = browser.URL
	return rig
}

var browserURL string

func webSub(t *testing.T, path string) map[string]any {
	t.Helper()
	k, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	auth := make([]byte, 16)
	rand.Read(auth)
	return map[string]any{"kind": "web", "endpoint": browserURL + path,
		"p256dh": enc64(k.PublicKey().Bytes()), "auth": enc64(auth)}
}

// openApproval opens a request as `token`, waits for its fan-out, then
// withdraws it (an account may only hold a few live requests).
func openApproval(t *testing.T, rig *pushRig, token string) {
	t.Helper()
	res := postJSON(t, rig.ts.URL+"/api/approvals", token, map[string]string{"commit": enc64(rand32(t))})
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("open approval: %d", res.StatusCode)
	}
	var out struct{ ID string }
	json.NewDecoder(res.Body).Decode(&out)
	rig.s.push.wg.Wait()
	do(t, "DELETE", rig.ts.URL+"/api/approvals/"+out.ID, token, nil, nil)
}

func TestPushConfigOffByDefault(t *testing.T) {
	ts, _ := newTestServer(t)
	res := do(t, "GET", ts.URL+"/api/push/config", "", nil, nil)
	var cfg struct {
		WebKey string `json:"web_key"`
		APNs   bool   `json:"apns"`
	}
	json.NewDecoder(res.Body).Decode(&cfg)
	if res.StatusCode != 200 || cfg.WebKey != "" || cfg.APNs {
		t.Fatalf("config with nothing set: %d %+v", res.StatusCode, cfg)
	}
	ts2, s2 := newTestServer(t)
	_, tok := seedUser(t, s2)
	// Not offered → 404 for either kind.
	if r := postJSON(t, ts2.URL+"/api/push/register", tok, map[string]any{"kind": "apns", "device_token": "aa"}); r.StatusCode != 404 {
		t.Fatalf("apns register when off: %d", r.StatusCode)
	}
	if r := postJSON(t, ts2.URL+"/api/push/register", tok, map[string]any{"kind": "web", "endpoint": "https://fcm.googleapis.com/x"}); r.StatusCode != 404 {
		t.Fatalf("web register when off: %d", r.StatusCode)
	}
}

func TestPushRegisterValidation(t *testing.T) {
	rig := newPushRig(t)
	base := rig.ts.URL
	_, tok := seedUser(t, rig.s)
	if r := postJSON(t, base+"/api/push/register", "", map[string]any{"kind": "apns", "device_token": "aa"}); r.StatusCode != 401 {
		t.Fatalf("no token: %d", r.StatusCode)
	}
	for _, bad := range []map[string]any{
		{"kind": "apns", "device_token": "not/hex"},
		{"kind": "fax"},
		{"kind": "web", "endpoint": "http://plain.example/x", "p256dh": "x", "auth": "y"},
		{"kind": "web", "endpoint": browserURL + "/x", "p256dh": enc64([]byte("short")), "auth": enc64(make([]byte, 16))},
	} {
		if r := postJSON(t, base+"/api/push/register", tok, bad); r.StatusCode != 400 {
			t.Fatalf("bad registration %v: want 400, got %d", bad, r.StatusCode)
		}
	}
	if r := postJSON(t, base+"/api/push/register", tok, map[string]any{"kind": "apns", "device_token": "AbCd01"}); r.StatusCode != 204 {
		t.Fatalf("good apns: %d", r.StatusCode)
	}
	if r := postJSON(t, base+"/api/push/register", tok, webSub(t, "/sub")); r.StatusCode != 204 {
		t.Fatalf("good web: %d", r.StatusCode)
	}
	// One registration per link token: the web one replaced the apns one.
	uid, _ := rig.s.store.linkTokenUser(hashToken(tok))
	regs, _ := rig.s.store.listPushRegs(uid)
	if len(regs) != 1 || regs[0].Kind != "web" {
		t.Fatalf("want one web registration, got %+v", regs)
	}
}

// The real allowlist: only the browsers' push services.
func TestKnownPushHosts(t *testing.T) {
	for _, h := range []string{"fcm.googleapis.com", "updates.push.services.mozilla.com", "web.push.apple.com", "wns2-par02p.notify.windows.com"} {
		if !knownPushHost(h) {
			t.Errorf("%s should be allowed", h)
		}
	}
	for _, h := range []string{"127.0.0.1", "localhost", "evil.example", "fcm.googleapis.com.evil.example", "notify.windows.com.evil"} {
		if knownPushHost(h) {
			t.Errorf("%s must not be allowed", h)
		}
	}
	p := newApprovalPush("", "", "pub", "priv", "")
	if p.validEndpoint("https://user@fcm.googleapis.com/x") || p.validEndpoint("http://fcm.googleapis.com/x") {
		t.Error("credentials or plain http must be refused")
	}
}

// The fan-out pings the account's OTHER registered devices — never the one
// asking, never another account's.
func TestApprovalPushFanOut(t *testing.T) {
	rig := newPushRig(t)
	base := rig.ts.URL
	uid, approverApp := seedUser(t, rig.s)
	approverWeb, _ := rig.s.store.createLinkToken(uid)
	asking, _ := rig.s.store.createLinkToken(uid)
	_, stranger := seedUser(t, rig.s)
	postJSON(t, base+"/api/push/register", approverApp, map[string]any{"kind": "apns", "device_token": "aa11"})
	postJSON(t, base+"/api/push/register", approverWeb, webSub(t, "/sub"))
	postJSON(t, base+"/api/push/register", asking, map[string]any{"kind": "apns", "device_token": "bb22"})
	postJSON(t, base+"/api/push/register", stranger, map[string]any{"kind": "apns", "device_token": "cc33"})

	openApproval(t, rig, asking)
	apnsHits, webHits := rig.hits()
	if len(apnsHits) != 1 || apnsHits[0] != "aa11" || webHits != 1 {
		t.Fatalf("fan-out: apns=%v web=%d (want [aa11] and 1)", apnsHits, webHits)
	}
}

// Dead addresses are pruned; stale registrations expire unsent; the
// per-account limit bounds a burst of requests.
func TestApprovalPushPruneExpireLimit(t *testing.T) {
	rig := newPushRig(t)
	base := rig.ts.URL
	uid, dead := seedUser(t, rig.s)
	stale, _ := rig.s.store.createLinkToken(uid)
	live, _ := rig.s.store.createLinkToken(uid)
	asking, _ := rig.s.store.createLinkToken(uid)
	rig.relayGone["dead01"] = true
	postJSON(t, base+"/api/push/register", dead, map[string]any{"kind": "apns", "device_token": "dead01"})
	postJSON(t, base+"/api/push/register", live, map[string]any{"kind": "apns", "device_token": "1111"})
	old := pushReg{Kind: "apns", DeviceToken: "57a1e", Updated: time.Now().Add(-pushRegTTL - time.Hour).Unix()}
	rig.s.store.putPushReg(uid, hashToken(stale), old)

	openApproval(t, rig, asking)
	regs, _ := rig.s.store.listPushRegs(uid)
	if len(regs) != 1 || regs[0].TokenHash != hashToken(live) {
		t.Fatalf("after fan-out want only the live registration, got %+v", regs)
	}
	for _, h := range func() []string { a, _ := rig.hits(); return a }() {
		if h == "57a1e" {
			t.Fatal("an expired registration was pushed to")
		}
	}

	// Burst: the limiter allowed 1 above; 2 more pass, then it holds.
	for i := 0; i < 2; i++ {
		openApproval(t, rig, asking)
	}
	before, _ := rig.hits()
	openApproval(t, rig, asking) // the 4th ask (approvals allow 5) — no push
	after, _ := rig.hits()
	if len(after) != len(before) {
		t.Fatalf("per-account push limit didn't hold: %d → %d", len(before), len(after))
	}
}

// A registration dies with its session: unregister, and a device removal's
// revocation (devicesessions.go).
func TestPushRegistrationDiesWithSession(t *testing.T) {
	rig := newPushRig(t)
	base := rig.ts.URL
	uid, remover := seedUser(t, rig.s)
	removed, _ := rig.s.store.createLinkToken(uid)
	key := rand32(t)
	postJSON(t, base+"/api/device-session", removed, map[string]string{"tag": deviceTagFor(key)})
	postJSON(t, base+"/api/push/register", removed, map[string]any{"kind": "apns", "device_token": "ab"})
	postJSON(t, base+"/api/push/register", remover, map[string]any{"kind": "apns", "device_token": "cd"})

	postJSON(t, base+"/api/device-session/revoke", remover, map[string]string{"key": enc64(key)})
	regs, _ := rig.s.store.listPushRegs(uid)
	if len(regs) != 1 || regs[0].DeviceToken != "cd" {
		t.Fatalf("after revoke want only the remover's registration, got %+v", regs)
	}
	if r := postJSON(t, base+"/api/push/unregister", remover, nil); r.StatusCode != 204 {
		t.Fatalf("unregister: %d", r.StatusCode)
	}
	if regs, _ := rig.s.store.listPushRegs(uid); len(regs) != 0 {
		t.Fatalf("after unregister want none, got %+v", regs)
	}
	if r := postJSON(t, base+"/api/push/unregister", "", nil); r.StatusCode != 401 {
		t.Fatalf("unregister without a token: %d", r.StatusCode)
	}
}

// The service worker is served at the root with its own tight CSP.
func TestServiceWorkerServed(t *testing.T) {
	ts, _ := newTestServer(t)
	res := do(t, "GET", ts.URL+"/sw.js", "", nil, nil)
	b, _ := io.ReadAll(res.Body)
	if res.StatusCode != 200 || !strings.Contains(string(b), "A device wants to open your spaces") ||
		!strings.HasPrefix(res.Header.Get("Content-Type"), "text/javascript") {
		t.Fatalf("sw.js: %d %q", res.StatusCode, res.Header.Get("Content-Type"))
	}
}
