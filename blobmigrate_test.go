package main

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// "{host}" in LCHAT_BLOB_S3_PREFIX expands to the space, so one fleet-wide
// setting keeps every space's blobs apart; unset keeps the bare host.
func TestBlobPrefixHostPlaceholder(t *testing.T) {
	t.Setenv("AWS_ACCESS_KEY_ID", "test")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "test")
	t.Setenv("AWS_REGION", "auto")
	for prefix, want := range map[string]string{
		"blobs/{host}": "blobs/space.example.com",
		"":             "space.example.com",
		"fixed":        "fixed",
	} {
		s, err := newS3BlobStore(&s3BlobConfig{Bucket: "b", Prefix: prefix, Endpoint: "http://127.0.0.1:1"}, t.TempDir(), nil, "space.example.com")
		if err != nil {
			t.Fatal(err)
		}
		if s.prefix != want {
			t.Errorf("prefix %q → %q, want %q", prefix, s.prefix, want)
		}
	}
}

// The sweep moves pre-flip disk blobs into S3, retires each disk copy into
// .migrated/ only once the object reads back at the right size, never treats
// a spool file as a blob, and is a no-op on a second pass.
func TestBlobMigrateDisk(t *testing.T) {
	store, fake, disk := newTestS3Store(t)
	payload := []byte("old ciphertext from before the flip")
	if err := os.WriteFile(filepath.Join(disk.dir, "abc123"), payload, 0o600); err != nil {
		t.Fatal(err)
	}
	// An in-flight upload's spool file and a dot-entry must be left alone.
	os.WriteFile(filepath.Join(disk.dir, "up.42.part"), []byte("half"), 0o600)
	os.WriteFile(filepath.Join(disk.dir, ".keep"), nil, 0o600)

	n, err := store.migrateDiskOnce(32)
	if err != nil || n != 1 {
		t.Fatalf("migrateDiskOnce = %d, %v; want 1, nil", n, err)
	}
	if got := fake.objects["/test-bucket/space.example.com/abc123"]; string(got) != string(payload) {
		t.Fatalf("S3 object = %q, want the disk bytes", got)
	}
	if _, err := os.Stat(filepath.Join(disk.dir, "abc123")); !os.IsNotExist(err) {
		t.Error("disk copy still in the fallback dir")
	}
	if b, err := os.ReadFile(filepath.Join(disk.dir, migratedSubdir, "abc123")); err != nil || string(b) != string(payload) {
		t.Errorf("retired copy missing from %s/: %v", migratedSubdir, err)
	}
	if _, err := os.Stat(filepath.Join(disk.dir, "up.42.part")); err != nil {
		t.Error("spool file was touched")
	}

	// Served from S3 now that the disk copy is out of the fallback's sight.
	r, size, _, err := store.open("abc123")
	if err != nil {
		t.Fatalf("open after migrate: %v", err)
	}
	got, _ := io.ReadAll(r)
	r.Close()
	if size != int64(len(payload)) || string(got) != string(payload) {
		t.Errorf("read back %q (%d), want the original", got, size)
	}

	puts := fake.puts
	if n, err := store.migrateDiskOnce(32); err != nil || n != 0 {
		t.Fatalf("second pass = %d, %v; want 0, nil", n, err)
	}
	if fake.puts != puts {
		t.Error("second pass uploaded again")
	}
}

// A blob already in S3 at the right size (a pass that crashed after its PUT)
// is retired without a second upload.
func TestBlobMigrateSkipsUploadWhenPresent(t *testing.T) {
	store, fake, disk := newTestS3Store(t)
	payload := []byte("already there")
	os.WriteFile(filepath.Join(disk.dir, "xyz"), payload, 0o600)
	fake.objects["/test-bucket/space.example.com/xyz"] = payload
	if n, err := store.migrateDiskOnce(32); err != nil || n != 1 {
		t.Fatalf("migrateDiskOnce = %d, %v", n, err)
	}
	if fake.puts != 0 {
		t.Errorf("uploaded %d time(s); the object was already there", fake.puts)
	}
}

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
