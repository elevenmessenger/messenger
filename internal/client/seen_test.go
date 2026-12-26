package client

import (
	"maps"
	"testing"
)

func TestSeenRoundTrip(t *testing.T) {
	dir := t.TempDir()
	for _, path := range []string{dir + "/bot.json", dir + "/bots.db#eleven"} {
		if ids, err := LoadSeen(path); ids != nil || err != nil {
			t.Fatalf("%s: nothing saved yet: %v %v", path, ids, err)
		}
		for _, want := range []map[string]int64{{}, {"a": 1, "b": 2}, {"b": 9007199254740993}} {
			if err := SaveSeen(path, want); err != nil {
				t.Fatal(err)
			}
			if got, err := LoadSeen(path); got == nil || err != nil || !maps.Equal(got, want) {
				t.Fatalf("%s: got %v (%v), want %v", path, got, err, want)
			}
		}
	}
	// Another bot in the same file has its own.
	if ids, err := LoadSeen(dir + "/bots.db#deploys"); ids != nil || err != nil {
		t.Fatalf("another bot's: %v %v", ids, err)
	}
}
