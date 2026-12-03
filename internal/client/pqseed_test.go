package client

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// 🤖 The ML-KEM seed survives every Go hand-off it rides
// (docs/pq-key-wrap.md § Rollout step 3).

func TestKeepSeed(t *testing.T) {
	id := func(seed string) *Session {
		return &Session{Token: "t", UserPub: "P", UserPriv: "K", UserPqPriv: seed}
	}
	if got := KeepSeed(id("SEED"), id("")); got.UserPqPriv != "SEED" {
		t.Fatalf("older copy of the same identity dropped the seed: %+v", got)
	}
	if got := KeepSeed(id("SEED"), id("MINE")); got.UserPqPriv != "MINE" {
		t.Fatalf("incoming seed overwritten: %+v", got)
	}
	// A sibling device: its own token, the same keypair.
	sibling := &Session{Token: "other-device", UserPub: "P", UserPriv: "K"}
	if got := KeepSeed(id("SEED"), sibling); got.UserPqPriv != "SEED" {
		t.Fatalf("sibling device dropped the seed: %+v", got)
	}
	other := &Session{Token: "t", UserPub: "P2", UserPriv: "K2"}
	if got := KeepSeed(id("SEED"), other); got.UserPqPriv != "" {
		t.Fatalf("a different identity inherited a seed: %+v", got)
	}
	if got := KeepSeed(nil, id("")); got.UserPqPriv != "" {
		t.Fatalf("nil prev: %+v", got)
	}
}

func TestSessionFileCarriesSeed(t *testing.T) {
	dir := t.TempDir()
	with := filepath.Join(dir, "with.json")
	if err := (&Session{Token: "t", UserPub: "P", UserPriv: "K", UserPqPriv: "SEED"}).Save(with); err != nil {
		t.Fatal(err)
	}
	got, err := LoadSession(with)
	if err != nil || got.UserPqPriv != "SEED" {
		t.Fatalf("file round trip: %+v %v", got, err)
	}
	// No seed: the file is exactly the pre-seed shape (the Node sidecar reads it).
	without := filepath.Join(dir, "without.json")
	if err := (&Session{Token: "t", UserPub: "P", UserPriv: "K"}).Save(without); err != nil {
		t.Fatal(err)
	}
	raw, _ := os.ReadFile(without)
	if strings.Contains(string(raw), "userPqPriv") {
		t.Fatalf("seedless session file grew a field:\n%s", raw)
	}

	db := filepath.Join(dir, "s.db") + "#bot"
	if err := (&Session{Token: "t", UserPub: "P", UserPriv: "K", UserPqPriv: "SEED"}).Save(db); err != nil {
		t.Fatal(err)
	}
	if got, err := LoadSession(db); err != nil || got.UserPqPriv != "SEED" {
		t.Fatalf("db round trip: %+v %v", got, err)
	}
}

func TestVaultEntryCarriesSeed(t *testing.T) {
	s := VaultServer{URL: "https://a.11ch.at/", Credentials: &VaultCredentials{Token: "t", UserPub: "P", UserPriv: "K", UserPqPriv: "SEED"}}
	if got := s.Session(); got.UserPqPriv != "SEED" {
		t.Fatalf("vault → session dropped the seed: %+v", got)
	}
}
