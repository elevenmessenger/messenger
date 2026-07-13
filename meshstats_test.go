package main

// Tests for meshstats.go: the band thresholds must match
// deploy/status-publish.sh's pct_band/load_word bit-for-bit (both sides
// compute the same word for the same box, whichever process does it), the
// whimsical label algorithm must match status-publish.sh's box_label
// bit-for-bit too (TestBoxLabelMatchesBash pins a real bash-computed
// example), and computeBoxStats must derive asleep from awake (never probe
// them separately, so the two counts can't disagree).

import (
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

func TestPctBandThresholds(t *testing.T) {
	cases := []struct {
		pct  int
		want int
	}{
		{0, 0}, {69, 0}, {70, 1}, {90, 1}, {91, 2}, {100, 2},
	}
	for _, c := range cases {
		if got := pctBand(c.pct); got != c.want {
			t.Errorf("pctBand(%d) = %d, want %d", c.pct, got, c.want)
		}
	}
}

func TestLoadWord(t *testing.T) {
	if loadWord(0) != "comfortable" || loadWord(1) != "busy" || loadWord(2) != "critical" {
		t.Fatal("loadWord vocabulary must match status-publish.sh's load_word exactly")
	}
}

func TestMemLoadWord(t *testing.T) {
	dir := t.TempDir()
	write := func(total, avail int64) {
		content := ""
		if total > 0 {
			content += "MemTotal:       " + strconv.FormatInt(total, 10) + " kB\n"
		}
		if avail > 0 {
			content += "MemAvailable:   " + strconv.FormatInt(avail, 10) + " kB\n"
		}
		if err := os.WriteFile(filepath.Join(dir, "meminfo"), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	orig := meminfoPath
	meminfoPath = filepath.Join(dir, "meminfo")
	defer func() { meminfoPath = orig }()

	write(1000, 500) // 50% used -> comfortable
	if w, ok := memLoadWord(); !ok || w != "comfortable" {
		t.Fatalf("50%% used: got %q, %v", w, ok)
	}
	write(1000, 250) // 75% used -> busy
	if w, ok := memLoadWord(); !ok || w != "busy" {
		t.Fatalf("75%% used: got %q, %v", w, ok)
	}
	write(1000, 50) // 95% used -> critical
	if w, ok := memLoadWord(); !ok || w != "critical" {
		t.Fatalf("95%% used: got %q, %v", w, ok)
	}

	meminfoPath = filepath.Join(dir, "does-not-exist")
	if _, ok := memLoadWord(); ok {
		t.Fatal("unreadable meminfo should report ok=false, never guess")
	}
}

// Cross-checked against the real bash script: running status-publish.sh's own
// box_label() function against the same seed input produces the identical
// "phileas-juggling" — pinning that the two word lists and hash-index math
// haven't drifted apart.
func TestBoxLabelMatchesBash(t *testing.T) {
	dir := t.TempDir()
	idFile := filepath.Join(dir, "machine-id")
	if err := os.WriteFile(idFile, []byte("test-machine-id-fixture-12345"), 0o644); err != nil {
		t.Fatal(err)
	}
	orig := machineIDPath
	machineIDPath = idFile
	defer func() { machineIDPath = orig }()

	if got, want := boxLabel(), "phileas-juggling"; got != want {
		t.Fatalf("boxLabel() = %q, want %q (bash's box_label for the same seed)", got, want)
	}
}

// computeBoxStats must derive asleep = hibernating total - awake, never
// probe them independently, and count only actAwake (not a mid-wake/mid-stop
// transient) as "awake".
func TestComputeBoxStats(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	for _, h := range []string{"a.11ch.at", "b.11ch.at", "c.11ch.at"} {
		if err := reg.upsert(Route{Host: h, Kind: "instance", Socket: "/tmp/" + h + ".sock", Hibernate: true}); err != nil {
			t.Fatal(err)
		}
	}
	// A non-hibernating route must not count toward the hibernating total.
	if err := reg.upsert(Route{Host: "systemd.11ch.at", Kind: "instance", Socket: "/tmp/x.sock", Hibernate: false}); err != nil {
		t.Fatal(err)
	}

	act := newActivator(hibernateConfig{Bucket: "test-bucket"}, &fakeBackend{}, reg)
	act.entries["a.11ch.at"] = &actEntry{host: "a.11ch.at", state: actAwake}
	act.entries["b.11ch.at"] = &actEntry{host: "b.11ch.at", state: actWaking} // not yet awake

	stats := computeBoxStats(reg, act)
	if stats.Label == "" {
		t.Fatal("Label must be populated")
	}
	if stats.Awake == nil || *stats.Awake != 1 {
		t.Fatalf("Awake = %v, want 1 (only actAwake counts)", stats.Awake)
	}
	if stats.Asleep == nil || *stats.Asleep != 2 {
		t.Fatalf("Asleep = %v, want 2 (3 hibernating - 1 awake)", stats.Asleep)
	}
}
