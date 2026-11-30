package tunnel

// 🤖 Catch-all mode: the gateway as a Carloku app, where a wildcard
// catch-all domain claim routes every name to the one instance and nothing
// is published per tunnel (no OnRegister/OnClose).

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// get sends one request to the gateway as if it arrived for host.
func get(t *testing.T, srv *httptest.Server, host, path string, hdr http.Header) (int, string) {
	t.Helper()
	req, err := http.NewRequest("GET", srv.URL+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Host = host
	for k, v := range hdr {
		req.Header[k] = v
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("GET %s%s: %v", host, path, err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(body)
}

// runClient starts a tunnel client and returns its public host once ready.
func runClient(t *testing.T, ctx context.Context, cl *Client) string {
	t.Helper()
	ready := make(chan string, 1)
	done := make(chan error, 1)
	go func() { done <- cl.Run(ctx, func(h string) { ready <- h }) }()
	select {
	case h := <-ready:
		return h
	case err := <-done:
		t.Fatalf("client exited early: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("no ready")
	}
	return ""
}

func catchAllGateway(t *testing.T, claims *Claims) (*Gateway, *httptest.Server) {
	t.Helper()
	gw := &Gateway{Domain: "relay.test", CatchAll: true, Build: "abc1234", DialTimeout: 5 * time.Second}
	if claims != nil {
		gw.RelayDomain = "relay.test"
		gw.ClaimsDB = claims
	}
	srv := httptest.NewServer(gw)
	t.Cleanup(srv.Close)
	u, _ := url.Parse(srv.URL)
	gw.ControlHost = u.Hostname()
	return gw, srv
}

// Every name reaches the gateway: a live tunnel is proxied with no route
// published, a tunnel-shaped name with no tunnel gets the router's 404, and
// /healthz answers "ok <build>" on any name that can't be a tunnel (the
// platform's probes) while a live tunnel's /healthz goes to its instance.
func TestCatchAllServesEveryName(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/version":
			io.WriteString(w, `{"build":"test","version":"test-1"}`)
		case "/healthz":
			io.WriteString(w, "the instance's own healthz")
		default:
			io.WriteString(w, "instance at "+r.Host)
		}
	}))
	defer backend.Close()
	gw, srv := catchAllGateway(t, nil)
	if gw.OnRegister != nil || gw.OnClose != nil {
		t.Fatal("catch-all mode must publish nothing")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	host := runClient(t, ctx, &Client{Gateway: srv.URL, LocalAddr: strings.TrimPrefix(backend.URL, "http://")})
	if !strings.HasPrefix(host, "try-") || !strings.HasSuffix(host, ".relay.test") {
		t.Fatalf("unexpected host %q", host)
	}

	if code, body := get(t, srv, host, "/", nil); code != 200 || body != "instance at "+host {
		t.Fatalf("live tunnel: %d %q", code, body)
	}
	if code, body := get(t, srv, host, "/healthz", nil); code != 200 || body != "the instance's own healthz" {
		t.Fatalf("a tunnel's /healthz belongs to its instance: %d %q", code, body)
	}
	for _, h := range []string{"try-zzzzz.relay.test", "r-zzzzzzzz.relay.test", "relay.test", "anything.relay.test"} {
		if code, body := get(t, srv, h, "/", nil); code != http.StatusNotFound || !strings.Contains(body, "unknown host") {
			t.Errorf("%s: %d %q, want the router's 404", h, code, body)
		}
	}
	if code, _ := get(t, srv, "try-zzzzz.relay.test", "/healthz", nil); code != http.StatusNotFound {
		t.Errorf("a tunnel-shaped name with no tunnel must not report healthy: %d", code)
	}
	for _, h := range []string{gw.ControlHost, "eleven-tunnel.example.carlos", "vet", "relay.test"} {
		if code, body := get(t, srv, h, "/healthz", nil); code != 200 || body != "ok abc1234\n" {
			t.Errorf("%s/healthz: %d %q, want ok <build>", h, code, body)
		}
	}

	// The client leaving retires the name with nothing to unpublish.
	cancel()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if code, _ := get(t, srv, host, "/", nil); code == http.StatusNotFound {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("a closed tunnel's name never went back to 404")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// The router-box mode keeps its old answer for a name with no tunnel (only a
// stale route can reach it there).
func TestRegistryModeUnknownHostUnchanged(t *testing.T) {
	gw := &Gateway{Domain: "test.local"}
	srv := httptest.NewServer(gw)
	defer srv.Close()
	u, _ := url.Parse(srv.URL)
	gw.ControlHost = u.Hostname()
	if code, _ := get(t, srv, "try-zzzzz.test.local", "/", nil); code != http.StatusBadGateway {
		t.Fatalf("registry mode unknown host: %d, want 502", code)
	}
	if code, body := get(t, srv, gw.ControlHost, "/healthz", nil); code != 200 || body != "ok\n" {
		t.Fatalf("no Build: %d %q, want plain ok", code, body)
	}
}

// The cutover carries relay claims as a VACUUM INTO copy of the old
// gateway's database (lchat service snapshot) seeded into the new instance:
// a relay that reconnects to the new gateway keeps its hostname.
func TestCatchAllRelayKeepsNameAcrossSeededCopy(t *testing.T) {
	backend := fakeInstance(t)
	oldClaims, err := OpenClaims(filepath.Join(t.TempDir(), "tunnel-claims.db"))
	if err != nil {
		t.Fatal(err)
	}
	_, oldSrv := catchAllGateway(t, oldClaims)
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	newClient := func(gateway string) *Client {
		return &Client{Gateway: gateway, LocalAddr: strings.TrimPrefix(backend.URL, "http://"), Identity: priv}
	}

	ctx1, cancel1 := context.WithCancel(context.Background())
	host := runClient(t, ctx1, newClient(oldSrv.URL))
	cancel1()
	if !strings.HasPrefix(host, "r-") || !strings.HasSuffix(host, ".relay.test") {
		t.Fatalf("unexpected relay host %q", host)
	}

	seed := filepath.Join(t.TempDir(), "seed.db")
	if _, err := oldClaims.sql.Exec("VACUUM INTO ?", seed); err != nil {
		t.Fatal(err)
	}
	newClaims, err := OpenClaims(seed)
	if err != nil {
		t.Fatal(err)
	}
	_, newSrv := catchAllGateway(t, newClaims)
	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	if got := runClient(t, ctx2, newClient(newSrv.URL)); got != host {
		t.Fatalf("after the seeded move the relay got %q, want its claimed %q", got, host)
	}
	if code, body := get(t, newSrv, host, "/", nil); code != 200 || body != "instance says hi" {
		t.Fatalf("relay through the new gateway: %d %q", code, body)
	}
}

// The per-IP limiter keys on the address the front proxy wrote — the
// rightmost X-Forwarded-For entry — so a client can't choose its own bucket.
func TestClientIPRightmostForwardedFor(t *testing.T) {
	for _, c := range []struct {
		xff  []string
		want string
	}{
		{nil, "192.0.2.9"},
		{[]string{"203.0.113.7"}, "203.0.113.7"},
		{[]string{"198.51.100.1, 203.0.113.7"}, "203.0.113.7"},
		{[]string{"198.51.100.1", "203.0.113.7"}, "203.0.113.7"},
		{[]string{" 203.0.113.7 "}, "203.0.113.7"},
	} {
		r := httptest.NewRequest("GET", "/", nil)
		r.RemoteAddr = "192.0.2.9:4242"
		for _, v := range c.xff {
			r.Header.Add("X-Forwarded-For", v)
		}
		if got := clientIP(r); got != c.want {
			t.Errorf("XFF %q: got %q, want %q", c.xff, got, c.want)
		}
	}
}
