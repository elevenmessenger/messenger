package main

// 🤖 The brakes on home's open endpoints: how often one visitor may call them,
// and how often everyone together may do the two things that need a cap of
// their own (guessing an email code, and having us send mail).
//
// Home used to keep one allowance per PEER address, ten calls a minute. Behind
// a proxy every request has the same peer, so all members shared those ten:
// two or three people signing in at once could lock everyone else out for a
// minute. visitorKey reads the address the proxy wrote instead.
//
// A visitor is often a room: a team, a class or a meetup behind one address.
// Signing up takes about seven of these calls, so the allowance is sized for
// a room. It isn't what protects an account. Passkeys, Apple, Google and the
// rest prove themselves with a signature nobody can guess, and phrases have
// their own tighter brake (phraseGate). The six-digit email code is the one
// guessable thing, so wrong codes are counted separately and capped for
// everyone together at the old rate: spreading guesses over many addresses,
// or many machines, buys nothing.

import (
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	// One visitor, all the endpoints behind rateLimited: about seventeen
	// sign-ups at once, then about eight a minute.
	visitorBurst  = 120
	visitorPerSec = 1.0

	// Wrong email codes. The caps for everyone are what the old shared
	// allowance gave (ten, then ten a minute). One visitor gets less, so one
	// alone can't use it all up for the rest, but more than the five tries a
	// single code allows: mistyping one code must not block the next.
	wrongCodeBurst         = 10
	wrongCodePerSec        = 10.0 / 60
	visitorWrongCodeBurst  = 7
	visitorWrongCodePerSec = 5.0 / 60

	// Mail to an address the caller typed: a sign-in code, or an invite
	// request. One visitor gets half.
	mailBurst         = 60
	mailPerSec        = 1.0
	visitorMailBurst  = 30
	visitorMailPerSec = 0.5
)

// ---- whose allowance ------------------------------------------------------------

// visitorKey says whose allowance a request spends. Behind the proxy (the only
// public path in our deployments: Carloku's edge, or the router) every request
// comes from one peer, and the proxy stamps X-Forwarded-For; the RIGHTMOST
// entry is the one the proxy itself wrote, so nothing a client sends can
// choose its bucket. IPv6 buckets per /56 (rotating inside one delegation
// buys nothing — the demo gate's rule). Direct/dev setups fall back to the
// peer address.
//
// Caveat for a self-hoster serving home on direct TCP with no proxy in
// front: X-Forwarded-For is then client-written, so a client can pick its
// own bucket. The caps for everyone together still hold; put home behind a
// proxy that sets the header if the rest matters.
func visitorKey(r *http.Request) string {
	raw := ""
	if xff := r.Header.Values("X-Forwarded-For"); len(xff) > 0 {
		last := xff[len(xff)-1]
		if i := strings.LastIndexByte(last, ','); i >= 0 {
			last = last[i+1:]
		}
		raw = strings.TrimSpace(last)
	}
	ip := net.ParseIP(raw)
	if ip == nil {
		host, _, err := net.SplitHostPort(r.RemoteAddr)
		if err != nil {
			host = r.RemoteAddr
		}
		if ip = net.ParseIP(host); ip == nil {
			return host
		}
	}
	if v4 := ip.To4(); v4 != nil {
		return v4.String()
	}
	return ip.Mask(net.CIDRMask(56, 128)).String() + "/56"
}

// ---- the brakes -----------------------------------------------------------------

func (s *Server) rateLimited(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.limiter.allow(visitorKey(r)) {
			tooMany(w)
			return
		}
		next(w, r)
	}
}

// mailLimited sits inside rateLimited on the endpoints that send mail.
func (s *Server) mailLimited(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.mailCap.allow(visitorKey(r)) {
			tooMany(w)
			return
		}
		next(w, r)
	}
}

func tooMany(w http.ResponseWriter) { http.Error(w, "rate limited", http.StatusTooManyRequests) }

// sharedCap is a small allowance for everyone together, of which one visitor
// may use only part.
type sharedCap struct {
	mu           sync.Mutex
	visitor, all *rateLimiter
}

func newMailCap() *sharedCap {
	return &sharedCap{
		visitor: newRateLimiter(visitorMailBurst, visitorMailPerSec),
		all:     newRateLimiter(mailBurst, mailPerSec),
	}
}

func newWrongCodes() *sharedCap {
	return &sharedCap{
		visitor: newRateLimiter(visitorWrongCodeBurst, visitorWrongCodePerSec),
		all:     newRateLimiter(wrongCodeBurst, wrongCodePerSec),
	}
}

// allow spends one, or says there is none left.
func (c *sharedCap) allow(visitor string) bool {
	_, limited := c.check(visitor, func() bool { return false })
	return !limited
}

// check runs try and spends one only if it fails, so a right answer is free.
// With nothing left it refuses without running try: a right guess must not
// get through either. The lock covers both steps, or many guesses sent at
// once would all see the same last token. try must be quick.
func (c *sharedCap) check(visitor string, try func() bool) (ok, limited bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.visitor.has(visitor) || !c.all.has("") {
		return false, true
	}
	if try() {
		return true, false
	}
	c.visitor.allow(visitor)
	c.all.allow("")
	return false, false
}

// rateLimiter is a per-key token bucket. Buckets refill continuously and
// idle ones are swept when the map grows, so memory stays bounded.
type rateLimiter struct {
	mu      sync.Mutex
	buckets map[string]*bucket
	burst   float64
	perSec  float64
}

type bucket struct {
	tokens float64
	last   time.Time
}

func newRateLimiter(burst, perSec float64) *rateLimiter {
	return &rateLimiter{buckets: map[string]*bucket{}, burst: burst, perSec: perSec}
}

// allow spends one token from key's bucket, or says there is none.
func (rl *rateLimiter) allow(key string) bool { return rl.take(key, 1) }

// has looks without spending.
func (rl *rateLimiter) has(key string) bool { return rl.take(key, 0) }

func (rl *rateLimiter) take(key string, n float64) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	now := time.Now()
	if len(rl.buckets) > 10000 {
		// 🤖 Refill-aware: a bucket that has refilled by now is no state,
		// whatever its stored count says.
		for k, b := range rl.buckets {
			if b.tokens+now.Sub(b.last).Seconds()*rl.perSec >= rl.burst || now.Sub(b.last) > time.Hour {
				delete(rl.buckets, k)
			}
		}
		// 🤖 Hard cap: a flood of distinct keys (all still draining) must not
		// grow memory without bound — forgetting them forgives history,
		// which is the restart behaviour anyway.
		if len(rl.buckets) > 50000 {
			rl.buckets = map[string]*bucket{}
		}
	}
	b, ok := rl.buckets[key]
	if !ok {
		b = &bucket{tokens: rl.burst, last: now}
		rl.buckets[key] = b
	}
	b.tokens += now.Sub(b.last).Seconds() * rl.perSec
	if b.tokens > rl.burst {
		b.tokens = rl.burst
	}
	b.last = now
	if b.tokens < 1 {
		return false
	}
	b.tokens -= n
	return true
}
