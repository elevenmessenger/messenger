package main

// 🤖 The brakes in front of home's open endpoints (limits.go). In production
// a proxy talks to home over one socket, so these requests all come from one
// peer address, as they do there, and differ only in X-Forwarded-For.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

// from sends a JSON POST as the visitor whose X-Forwarded-For chain is xff.
func from(t *testing.T, ts *httptest.Server, xff, path string, body any) int {
	t.Helper()
	b, _ := json.Marshal(body)
	req, _ := http.NewRequest("POST", ts.URL+path, bytes.NewReader(b))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Forwarded-For", xff)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

// One visitor running dry must not stop anyone else signing in. Before
// limits.go every member shared one allowance of ten a minute.
func TestSignInLimitIsPerVisitor(t *testing.T) {
	ts, _ := newTestServer(t)
	spent := 0
	for from(t, ts, "203.0.113.7", "/api/login/begin", nil) == http.StatusOK {
		if spent++; spent > 1000 {
			t.Fatal("one visitor is never limited")
		}
	}
	if got := from(t, ts, "198.51.100.20", "/api/login/begin", nil); got != http.StatusOK {
		t.Fatalf("another visitor got %d after the first ran dry", got)
	}
	// The proxy writes the last entry; a client can only write earlier ones.
	if got := from(t, ts, "192.0.2.99, 203.0.113.7", "/api/login/begin", nil); got != http.StatusTooManyRequests {
		t.Fatalf("a made-up address bought a fresh allowance: %d", got)
	}
	// IPv6: a new address inside the same /56 is the same visitor.
	for from(t, ts, "2001:db8:1:100::1", "/api/login/begin", nil) == http.StatusOK {
	}
	if got := from(t, ts, "2001:db8:1:1ff::2", "/api/login/begin", nil); got != http.StatusTooManyRequests {
		t.Fatalf("same /56 bought a fresh allowance: %d", got)
	}
}

// Fifteen people at a meetup sign up at once on one network.
func TestSignInLimitFitsARoom(t *testing.T) {
	ts, _ := newTestServer(t)
	for person := 0; person < 15; person++ {
		for call := 0; call < 7; call++ { // a sign-up with Apple is about seven limited calls
			if got := from(t, ts, "203.0.113.7", "/api/register/begin", nil); got != http.StatusOK {
				t.Fatalf("person %d, call %d: %d", person+1, call+1, got)
			}
		}
	}
}

// A six-digit code is the one guessable thing here. Guesses are capped across
// ALL visitors, at the rate the old shared allowance gave.
func TestWrongCodesAreCappedForEveryoneTogether(t *testing.T) {
	ts, s, _ := emailServer(t)
	guess := func(visitor int) int {
		return from(t, ts, fmt.Sprintf("203.0.113.%d", visitor), "/api/email/verify",
			map[string]string{"email": fmt.Sprintf("v%d@example.com", visitor), "code": "000000"})
	}
	wrong := 0
	for v := 1; v <= 100; v++ {
		if guess(v) == http.StatusUnauthorized {
			wrong++
		}
	}
	if wrong < wrongCodeBurst || wrong > wrongCodeBurst+1 { // +1: a slow run refills
		t.Fatalf("100 visitors got %d guesses, want %d", wrong, wrongCodeBurst)
	}
	// And one visitor alone can't use them all up.
	s.wrongCodes = newWrongCodes()
	alone := 0
	for i := 0; i < 50; i++ {
		if guess(1) == http.StatusUnauthorized {
			alone++
		}
	}
	if alone >= wrongCodeBurst {
		t.Fatalf("one visitor spent all %d guesses", alone)
	}
	if got := guess(2); got != http.StatusUnauthorized {
		t.Fatalf("the next visitor got %d", got)
	}
}

// Right codes cost nothing, so a room signing in by email isn't held up.
func TestRightCodesDontCount(t *testing.T) {
	ts, _, sent := emailServer(t)
	for i := 0; i < 3*wrongCodeBurst; i++ {
		addr := fmt.Sprintf("p%d@example.com", i)
		if got := from(t, ts, "203.0.113.7", "/api/email/request", map[string]string{"email": addr}); got != http.StatusOK {
			t.Fatalf("person %d asking for a code: %d", i+1, got)
		}
		m := <-sent
		if got := from(t, ts, "203.0.113.7", "/api/email/verify", map[string]string{"email": addr, "code": m.code}); got != http.StatusOK {
			t.Fatalf("person %d with the right code: %d", i+1, got)
		}
	}
}

// Mail goes to an address the caller typed, so it has a cap of its own.
func TestMailIsCappedForEveryoneTogether(t *testing.T) {
	ts, s, _ := emailServer(t)
	s.mail = nil // the brake comes first; nothing needs sending
	passed := 0
	for v := 0; v < 200; v++ {
		if from(t, ts, fmt.Sprintf("203.0.113.%d", v), "/api/email/request", map[string]string{"email": "a@example.com"}) != http.StatusTooManyRequests {
			passed++
		}
	}
	if passed < mailBurst || passed > mailBurst+2 {
		t.Fatalf("%d mail requests passed, want %d", passed, mailBurst)
	}
}
