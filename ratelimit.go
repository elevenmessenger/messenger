package main

// Per-token write rate limiting — the gap the member-bots work makes urgent:
// once programmatic actors multiply, an unthrottled POST /api/messages or
// /api/schedule is a self-DoS waiting to happen. A classic token bucket per
// device token, in memory (an instance is one process; a restart forgiving
// the buckets is fine). People never notice these numbers; a runaway bot or
// script hits them within seconds.

import (
	"sync"
	"time"
)

// writeBurst is the bucket size and writeRefillPerSec the sustained rate:
// bursts of 30 writes, 2/second forever after. Vars, not consts, so tests can
// tighten them.
var (
	writeBurst        = 30.0
	writeRefillPerSec = 2.0
)

type bucket struct {
	tokens float64
	last   time.Time
}

type rateLimiter struct {
	mu      sync.Mutex
	buckets map[string]*bucket
}

func newRateLimiter() *rateLimiter {
	return &rateLimiter{buckets: map[string]*bucket{}}
}

// allow spends one write from the caller's bucket, reporting false when it's
// dry. Keyed by the (already-validated) device token's hash-safe value — the
// raw token never leaves the request path, and the map is bounded by the
// number of live devices.
func (rl *rateLimiter) allow(key string) bool {
	now := time.Now()
	rl.mu.Lock()
	defer rl.mu.Unlock()
	b := rl.buckets[key]
	if b == nil {
		b = &bucket{tokens: writeBurst, last: now}
		rl.buckets[key] = b
	}
	b.tokens = min(writeBurst, b.tokens+now.Sub(b.last).Seconds()*writeRefillPerSec)
	b.last = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}
