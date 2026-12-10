package messenger

import (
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
