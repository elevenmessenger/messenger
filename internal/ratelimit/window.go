package ratelimit

import (
	"sync"
	"time"
)

// Window is a single, global rolling-window cap: at most Max events in any
// Per-long window. For public endpoints where each hit costs an upstream API
// call (a Stripe session mint) but per-client bookkeeping isn't worth
// carrying — realistic traffic is one person at a time.
type Window struct {
	Max int
	Per time.Duration

	mu     sync.Mutex
	stamps []time.Time
}

// Allow records an event at now, reporting false (and recording nothing)
// when the window is already full.
func (l *Window) Allow(now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	keep := l.stamps[:0]
	for _, t := range l.stamps {
		if now.Sub(t) < l.Per {
			keep = append(keep, t)
		}
	}
	l.stamps = keep
	if len(l.stamps) >= l.Max {
		return false
	}
	l.stamps = append(l.stamps, now)
	return true
}
