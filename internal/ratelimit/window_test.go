package ratelimit

import (
	"testing"
	"time"
)

func TestWindow(t *testing.T) {
	l := Window{Max: 2, Per: time.Minute}
	now := time.Now()
	if !l.Allow(now) || !l.Allow(now) {
		t.Fatal("first two mints should pass")
	}
	if l.Allow(now) {
		t.Error("third mint inside the window should be refused")
	}
	if !l.Allow(now.Add(2 * time.Minute)) {
		t.Error("a fresh window should allow again")
	}
}
