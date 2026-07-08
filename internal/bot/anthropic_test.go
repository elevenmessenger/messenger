package bot

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
)

// The client retries transient failures (a dropped connection or a 5xx) and
// succeeds once the API responds — so a single "unexpected EOF" on the long
// build call no longer fails the whole build.
func TestAnthropicRetriesTransient(t *testing.T) {
	var mu sync.Mutex
	n := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		n++
		attempt := n
		mu.Unlock()
		switch attempt {
		case 1:
			// Drop the connection mid-response → the client sees a transport
			// error (like unexpected EOF).
			hj, ok := w.(http.Hijacker)
			if !ok {
				t.Fatal("no hijacker")
			}
			conn, _, _ := hj.Hijack()
			conn.Close()
		case 2:
			w.WriteHeader(http.StatusServiceUnavailable)
			w.Write([]byte("overloaded"))
		default:
			w.Write([]byte(`{"content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"}`))
		}
	}))
	defer srv.Close()

	c := &anthropicClient{key: "k", base: srv.URL, http: srv.Client()}
	resp, err := c.create(anthRequest{Model: "m", MaxTokens: 10, Messages: []anthMessage{{Role: "user", Content: "hi"}}})
	if err != nil {
		t.Fatalf("create should have retried to success: %v", err)
	}
	if resp.text() != "ok" {
		t.Fatalf("bad reply: %q", resp.text())
	}
	if n != 3 {
		t.Fatalf("expected 3 attempts (drop, 503, ok), got %d", n)
	}
}

// A deterministic 4xx (bad request / auth) is NOT retried — it would just fail
// the same way, so the caller learns immediately.
func TestAnthropicDoesNotRetry4xx(t *testing.T) {
	var mu sync.Mutex
	n := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		n++
		mu.Unlock()
		w.WriteHeader(http.StatusBadRequest)
		w.Write([]byte(`{"error":{"message":"bad"}}`))
	}))
	defer srv.Close()

	c := &anthropicClient{key: "k", base: srv.URL, http: srv.Client()}
	_, err := c.create(anthRequest{Model: "m", MaxTokens: 10, Messages: []anthMessage{{Role: "user", Content: "hi"}}})
	if err == nil {
		t.Fatal("expected an error")
	}
	var he *anthHTTPError
	if !errors.As(err, &he) || he.status != http.StatusBadRequest {
		t.Fatalf("expected a 400 anthHTTPError, got %v", err)
	}
	mu.Lock()
	defer mu.Unlock()
	if n != 1 {
		t.Fatalf("a 4xx must not be retried; got %d attempts", n)
	}
}
