package release

import (
	"path/filepath"
	"testing"
	"time"
)

func TestFirstSeenObservePruneAndEligibility(t *testing.T) {
	path := filepath.Join(t.TempDir(), "channel-first-seen.json")

	// A fresh box mints its jitter alongside the first observation.
	st := LoadFirstSeen(path)
	now := time.Now()
	if !st.Observe(&Manifest{Channels: map[string]Entry{"stable": {Version: "v0"}}}, now) {
		t.Fatal("first observation reported no change")
	}
	if st.Jitter < 0 || st.Jitter >= 0.25 {
		t.Fatalf("jitter %v outside [0, 0.25)", st.Jitter)
	}
	// Re-observing the same head is a no-op.
	if st.Observe(&Manifest{Channels: map[string]Entry{"stable": {Version: "v0"}}}, now.Add(time.Hour)) {
		t.Fatal("re-observation reported a change")
	}

	// Eligibility: firstSeen + delay*(1+jitter), exactly.
	st.Jitter = 0.2 // 0.25 is exclusive — loadFirstSeen clamps it as corrupt
	seen := st.Channels["stable"]["v0"]
	at, ok := st.EligibleAt("stable", "v0")
	if want := seen.Add(time.Duration(float64(72*time.Hour) * 1.2)); !ok || !at.Equal(want) {
		t.Fatalf("eligibleAt = %v ok=%v, want %v", at, ok, want)
	}
	if _, ok := st.EligibleAt("stable", "never-seen"); ok {
		t.Fatal("unseen version reported eligible time")
	}
	// An unseen version is held, an old one isn't, ignore always passes.
	if BakeHold(st, "stable", "never-seen", false, now) == "" {
		t.Fatal("unseen version not held")
	}
	if BakeHold(st, "stable", "never-seen", true, now) != "" {
		t.Fatal("ignore-bake didn't override")
	}
	st.Channels["stable"]["ancient"] = now.Add(-100 * time.Hour)
	if hold := BakeHold(st, "stable", "ancient", false, now); hold != "" {
		t.Fatalf("aged-out version still held: %s", hold)
	}

	// History is pruned to firstSeenKeep entries, oldest first — the current
	// head always survives.
	for i := 0; i < firstSeenKeep+5; i++ {
		st.Observe(&Manifest{Channels: map[string]Entry{
			"stable": {Version: string(rune('a' + i))},
		}}, now.Add(time.Duration(i)*time.Minute))
	}
	if n := len(st.Channels["stable"]); n != firstSeenKeep {
		t.Fatalf("history size = %d, want %d", n, firstSeenKeep)
	}
	if _, ok := st.Channels["stable"][string(rune('a'+firstSeenKeep+4))]; !ok {
		t.Fatal("newest head was pruned")
	}

	// The clock round-trips through disk.
	if err := st.Save(); err != nil {
		t.Fatal(err)
	}
	got := LoadFirstSeen(path)
	if got.Jitter != st.Jitter || len(got.Channels["stable"]) != firstSeenKeep {
		t.Fatalf("reload = jitter %v, %d entries", got.Jitter, len(got.Channels["stable"]))
	}
}
