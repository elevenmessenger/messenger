package tunnel

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// The whole loop, no router required: a local "instance" (plain HTTP +
// a WebSocket echo), a gateway, and a client tunnelling between them. Verifies
// ordinary requests, header passthrough, and — the part that matters for the
// chat — a live WebSocket upgraded end-to-end through the tunnel.
func TestTunnelEndToEnd(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/version":
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"build":"test","version":"test-1"}`)
		case "/ws":
			c, err := websocket.Accept(w, r, nil)
			if err != nil {
				return
			}
			defer c.CloseNow()
			ctx := r.Context()
			for {
				typ, data, err := c.Read(ctx)
				if err != nil {
					return
				}
				if err := c.Write(ctx, typ, append([]byte("echo:"), data...)); err != nil {
					return
				}
			}
		default:
			w.Header().Set("X-Seen-Host", r.Host)
			io.WriteString(w, "hello through the tunnel")
		}
	}))
	defer backend.Close()

	gw := &Gateway{Domain: "test.local", DialTimeout: 5 * time.Second}
	registered := make(chan string, 1)
	gw.OnRegister = func(host string) error { registered <- host; return nil }
	closed := make(chan string, 1)
	gw.OnClose = func(host string) { closed <- host }

	gwSrv := httptest.NewServer(gw)
	defer gwSrv.Close()
	u, _ := url.Parse(gwSrv.URL)
	gw.ControlHost = u.Hostname() // ServeHTTP compares hosts port-stripped

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	cl := &Client{Gateway: gwSrv.URL, LocalAddr: strings.TrimPrefix(backend.URL, "http://")}
	ready := make(chan string, 1)
	clientDone := make(chan error, 1)
	go func() { clientDone <- cl.Run(ctx, func(h string) { ready <- h }) }()

	var host string
	select {
	case host = <-ready:
	case err := <-clientDone:
		t.Fatalf("client exited early: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("no ready")
	}
	if !strings.HasPrefix(host, "try-") || !strings.HasSuffix(host, ".test.local") {
		t.Fatalf("unexpected host %q", host)
	}
	if got := <-registered; got != host {
		t.Fatalf("OnRegister got %q, ready got %q", got, host)
	}

	// A plain request, addressed to the slug host through the gateway.
	hostRewrite := func(rt http.RoundTripper) http.RoundTripper {
		return roundTripperFunc(func(r *http.Request) (*http.Response, error) {
			r.Host = host
			return rt.RoundTrip(r)
		})
	}
	httpc := &http.Client{Transport: hostRewrite(http.DefaultTransport.(*http.Transport).Clone())}
	resp, err := httpc.Get(gwSrv.URL + "/anything")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if string(body) != "hello through the tunnel" {
		t.Fatalf("body = %q", body)
	}
	if got := resp.Header.Get("X-Seen-Host"); got != host {
		t.Fatalf("backend saw Host %q, want %q (public hostname must reach the instance)", got, host)
	}

	// A WebSocket, upgraded end-to-end through the tunnel.
	wsCtx, wsCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer wsCancel()
	c, _, err := websocket.Dial(wsCtx, "ws://"+u.Host+"/ws", &websocket.DialOptions{
		HTTPClient: &http.Client{Transport: hostRewrite(http.DefaultTransport.(*http.Transport).Clone())},
	})
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer c.CloseNow()
	if err := c.Write(wsCtx, websocket.MessageText, []byte("ping")); err != nil {
		t.Fatalf("ws write: %v", err)
	}
	_, data, err := c.Read(wsCtx)
	if err != nil {
		t.Fatalf("ws read: %v", err)
	}
	if string(data) != "echo:ping" {
		t.Fatalf("ws echo = %q", data)
	}

	// Tearing the client down retires the route.
	cancel()
	select {
	case got := <-closed:
		if got != host {
			t.Fatalf("OnClose got %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("route never closed")
	}
}

// The per-IP limiter refuses the sixth tunnel in an hour from one address.
func TestTunnelRateLimit(t *testing.T) {
	gw := &Gateway{Domain: "test.local"}
	for range 5 {
		if err := gw.admit("203.0.113.9"); err != nil {
			t.Fatalf("admit: %v", err)
		}
		gw.byIP["203.0.113.9"] = append(gw.byIP["203.0.113.9"], time.Now())
	}
	if err := gw.admit("203.0.113.9"); err == nil {
		t.Fatal("sixth tunnel admitted")
	}
	if err := gw.admit("203.0.113.10"); err != nil {
		t.Fatalf("other address blocked: %v", err)
	}
}

// A backend that is not an Eleven instance is refused before its hostname is
// ever published.
func TestTunnelRejectsNonEleven(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "just a web server")
	}))
	defer backend.Close()

	gw := &Gateway{Domain: "test.local", DialTimeout: 5 * time.Second}
	registered := false
	gw.OnRegister = func(string) error { registered = true; return nil }
	gwSrv := httptest.NewServer(gw)
	defer gwSrv.Close()
	u, _ := url.Parse(gwSrv.URL)
	gw.ControlHost = u.Hostname()

	cl := &Client{Gateway: gwSrv.URL, LocalAddr: strings.TrimPrefix(backend.URL, "http://")}
	err := cl.Run(context.Background(), func(string) {})
	if err == nil || !strings.Contains(err.Error(), "only Eleven instances") {
		t.Fatalf("expected probe refusal, got %v", err)
	}
	if registered {
		t.Fatal("route was published for a non-Eleven backend")
	}
}

// The per-tunnel connection cap refuses dial-backs once live + in-flight
// connections hit the limit.
func TestTunnelConnCap(t *testing.T) {
	g := &Gateway{MaxConns: 2}
	tun := &liveTunnel{closed: make(chan struct{})}
	tun.conns.Store(2)
	if _, err := g.dialBack(context.Background(), tun); err == nil ||
		!strings.Contains(err.Error(), "connection cap") {
		t.Fatalf("expected cap refusal, got %v", err)
	}
	if got := tun.conns.Load(); got != 2 {
		t.Fatalf("refused dial leaked a slot: %d", got)
	}
}

type roundTripperFunc func(*http.Request) (*http.Response, error)

func (f roundTripperFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
