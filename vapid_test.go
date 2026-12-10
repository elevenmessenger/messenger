package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// With no keyfile and no legacy rows, LCHAT_VAPID_KEYS seeds the pair (the
// moved-space case) instead of minting one — and lands it in the keyfile.
func TestVAPIDSeededFromEnv(t *testing.T) {
	seed := "pub-from-the-old-box:priv-from-the-old-box"
	t.Setenv("LCHAT_VAPID_KEYS", seed)
	db, err := openDB(filepath.Join(t.TempDir(), "moved.example.com.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.sql.Close()
	pub, priv, err := db.ensureVAPID()
	if err != nil {
		t.Fatal(err)
	}
	if pub != "pub-from-the-old-box" || priv != "priv-from-the-old-box" {
		t.Fatalf("got %q/%q, want the seeded pair", pub, priv)
	}
	b, err := os.ReadFile(db.vapidPath)
	if err != nil || !strings.Contains(string(b), "pub-from-the-old-box") {
		t.Errorf("keyfile not written from the seed: %v", err)
	}
}

func TestVAPIDSeedMalformedRefuses(t *testing.T) {
	t.Setenv("LCHAT_VAPID_KEYS", "only-one-half")
	db, err := openDB(filepath.Join(t.TempDir(), "moved.example.com.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.sql.Close()
	if _, _, err := db.ensureVAPID(); err == nil {
		t.Fatal("a malformed seed minted a pair instead of refusing")
	}
}

// env export carries the env file plus the keyfile, sorted, one line each.
func TestEnvExport(t *testing.T) {
	dir := t.TempDir()
	host := "space.example.com"
	os.WriteFile(filepath.Join(dir, host+".env"), []byte("# kept\nLCHAT_ADMIN_TOKEN=tok\nLCHAT_ENTITLEMENT=paid\n"), 0o600)
	k, _ := json.Marshal(struct{ Public, Private string }{"P", "S"})
	os.WriteFile(filepath.Join(dir, host+".vapid"), k, 0o600)

	lines, err := envExport(dir, host)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"LCHAT_ADMIN_TOKEN=tok", "LCHAT_ENTITLEMENT=paid", "LCHAT_VAPID_KEYS=P:S"}
	if strings.Join(lines, "\n") != strings.Join(want, "\n") {
		t.Errorf("got\n%s\nwant\n%s", strings.Join(lines, "\n"), strings.Join(want, "\n"))
	}
	os.WriteFile(filepath.Join(dir, "quoted.example.com.env"), []byte("LCHAT_GROUP_NAME=Paul's space\n"), 0o600)
	if _, err := envExport(dir, "quoted.example.com"); err == nil {
		t.Error("a value Carloku would refuse exported anyway")
	}
	if _, err := envExport(dir, "missing.example.com"); err == nil {
		t.Error("a host with no env file exported nothing silently")
	}
}
