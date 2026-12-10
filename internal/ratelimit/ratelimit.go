// Package ratelimit is an in-memory, per-key token bucket: the brakes the
// messenger and its services put on endpoints a flood or a scraper abuses.
package ratelimit

import (
	"sync"
	"time"
)

// Limiter is a per-key token bucket. Buckets refill continuously and idle
// ones are swept when the map grows, so memory stays bounded.
type Limiter struct {
	mu      sync.Mutex
	buckets map[string]*bucket
	burst   float64
	perSec  float64
}

type bucket struct {
	tokens float64
	last   time.Time
}

// New returns a Limiter allowing burst requests at once per key, refilling
// at perSec tokens a second.
func New(burst, perSec float64) *Limiter {
	return &Limiter{buckets: map[string]*bucket{}, burst: burst, perSec: perSec}
}

// Allow spends one of key's tokens, reporting false when none is left.
func (rl *Limiter) Allow(key string) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	now := time.Now()
	if len(rl.buckets) > 10000 {
		for k, b := range rl.buckets {
			if b.tokens >= rl.burst || now.Sub(b.last) > time.Hour {
				delete(rl.buckets, k)
			}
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
	b.tokens--
	return true
}
