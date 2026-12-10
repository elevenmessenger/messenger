package blobstore

import (
	"io"
	"os"
	"path/filepath"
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
		s, err := NewS3(&S3Config{Bucket: "b", Prefix: prefix, Endpoint: "http://127.0.0.1:1"}, t.TempDir(), nil, "space.example.com")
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

	n, err := store.MigrateDiskOnce(32)
	if err != nil || n != 1 {
		t.Fatalf("MigrateDiskOnce = %d, %v; want 1, nil", n, err)
	}
	if got, _ := fake.Object("/test-bucket/space.example.com/abc123"); string(got) != string(payload) {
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
	r, size, _, err := store.Open("abc123")
	if err != nil {
		t.Fatalf("open after migrate: %v", err)
	}
	got, _ := io.ReadAll(r)
	r.Close()
	if size != int64(len(payload)) || string(got) != string(payload) {
		t.Errorf("read back %q (%d), want the original", got, size)
	}

	puts := fake.Puts()
	if n, err := store.MigrateDiskOnce(32); err != nil || n != 0 {
		t.Fatalf("second pass = %d, %v; want 0, nil", n, err)
	}
	if fake.Puts() != puts {
		t.Error("second pass uploaded again")
	}
}

// A blob already in S3 at the right size (a pass that crashed after its PUT)
// is retired without a second upload.
func TestBlobMigrateSkipsUploadWhenPresent(t *testing.T) {
	store, fake, disk := newTestS3Store(t)
	payload := []byte("already there")
	os.WriteFile(filepath.Join(disk.dir, "xyz"), payload, 0o600)
	fake.SetObject("/test-bucket/space.example.com/xyz", payload)
	if n, err := store.MigrateDiskOnce(32); err != nil || n != 1 {
		t.Fatalf("MigrateDiskOnce = %d, %v", n, err)
	}
	if fake.Puts() != 0 {
		t.Errorf("uploaded %d time(s); the object was already there", fake.Puts())
	}
}
