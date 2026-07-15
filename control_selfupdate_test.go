package main

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// selfUpdateEnv points every seam at temp doubles: a fake control binary on
// the same temp "filesystem" the download lands on, a fresh bake state, and a
// recording systemctl.
func selfUpdateEnv(t *testing.T, newBinary []byte) (self string, entry releaseEntry, calls *[]string) {
	t.Helper()
	oldOpt, oldSelf, oldSysctl, oldChannel := optDir, selfPath, systemctl, os.Getenv("LCHAT_CONTROL_CHANNEL")
	oldBuild := buildVersion
	buildVersion = "testold1" // the dev-build guard must not fire in these tests
	t.Cleanup(func() {
		optDir, selfPath, systemctl, buildVersion = oldOpt, oldSelf, oldSysctl, oldBuild
		os.Setenv("LCHAT_CONTROL_CHANNEL", oldChannel)
	})
	optDir = t.TempDir()
	self = filepath.Join(optDir, "lchat")
	if err := os.WriteFile(self, []byte("OLD-CONTROL-BINARY"), 0o755); err != nil {
		t.Fatal(err)
	}
	selfPath = func() (string, error) { return self, nil }
	var c []string
	calls = &c
	systemctl = func(args ...string) error {
		c = append(c, strings.Join(args, " "))
		return nil
	}
	os.Setenv("LCHAT_CONTROL_CHANNEL", "stable")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write(newBinary)
	}))
	t.Cleanup(srv.Close)
	sum := sha256.Sum256(newBinary)
	entry = releaseEntry{Version: "abc1234", URL: srv.URL + "/lchat", SHA256: hex.EncodeToString(sum[:]), Size: int64(len(newBinary)),
		ARM64URL: srv.URL + "/lchat-arm64", ARM64SHA256: hex.EncodeToString(sum[:]), ARM64Size: int64(len(newBinary))}
	return self, entry, calls
}

// The swap end to end: verified download, atomic install over the running
// path, a .prev rollback beside it, and the backend services bounced —
// router deliberately untouched.
func TestControlSelfUpdateSwaps(t *testing.T) {
	newBin := []byte("NEW-CONTROL-BINARY")
	self, entry, calls := selfUpdateEnv(t, newBin)
	m := &releaseManifest{Schema: 1, GeneratedAt: time.Now(), Channels: map[string]releaseEntry{"stable": entry}}

	// ignoreBake=true is the deliberate override path; the bake-hold path is
	// pinned separately below.
	controlSelfUpdate(m, loadFirstSeen(), false, true)

	got, err := os.ReadFile(self)
	if err != nil || string(got) != string(newBin) {
		t.Fatalf("control binary not swapped: %q %v", got, err)
	}
	prev, err := os.ReadFile(self + ".prev-" + buildVersion)
	if err != nil || string(prev) != "OLD-CONTROL-BINARY" {
		t.Fatalf("rollback copy missing/wrong: %q %v", prev, err)
	}
	joined := strings.Join(*calls, ";")
	if !strings.Contains(joined, "try-restart lchat-control.service") || !strings.Contains(joined, "try-restart lchat-cloud.service") {
		t.Fatalf("backend services not bounced: %v", *calls)
	}
	if strings.Contains(joined, "lchat-router") {
		t.Fatalf("the router must never restart on the timer's schedule: %v", *calls)
	}
}

// A head still inside its bake window is held — the trust plane is the LAST
// thing on a box that should take a new build.
func TestControlSelfUpdateHonorsBake(t *testing.T) {
	self, entry, calls := selfUpdateEnv(t, []byte("NEW"))
	m := &releaseManifest{Schema: 1, GeneratedAt: time.Now(), Channels: map[string]releaseEntry{"stable": entry}}
	bake := loadFirstSeen()
	bake.observe(m, time.Now()) // first sighting is now → inside the window

	controlSelfUpdate(m, bake, false, false)

	if got, _ := os.ReadFile(self); string(got) != "OLD-CONTROL-BINARY" {
		t.Fatalf("baking head must not install: %q", got)
	}
	if len(*calls) != 0 {
		t.Fatalf("no restarts while held: %v", *calls)
	}
}

// "off" and already-at-head are silent no-ops; a sha mismatch leaves the
// binary untouched (the verified-download contract, pinned here for the
// control path specifically).
func TestControlSelfUpdateNoOpsAndBadSha(t *testing.T) {
	self, entry, _ := selfUpdateEnv(t, []byte("NEW"))

	os.Setenv("LCHAT_CONTROL_CHANNEL", "off")
	controlSelfUpdate(&releaseManifest{Channels: map[string]releaseEntry{"stable": entry}}, loadFirstSeen(), false, true)
	if got, _ := os.ReadFile(self); string(got) != "OLD-CONTROL-BINARY" {
		t.Fatal("off must be a no-op")
	}
	os.Setenv("LCHAT_CONTROL_CHANNEL", "stable")

	same := entry
	same.Version = buildVersion
	controlSelfUpdate(&releaseManifest{Channels: map[string]releaseEntry{"stable": same}}, loadFirstSeen(), false, true)
	if got, _ := os.ReadFile(self); string(got) != "OLD-CONTROL-BINARY" {
		t.Fatal("at-head must be a no-op")
	}

	bad := entry
	bad.SHA256 = strings.Repeat("00", 32)
	bad.ARM64SHA256 = strings.Repeat("00", 32) // whichever arch runs the test
	controlSelfUpdate(&releaseManifest{Channels: map[string]releaseEntry{"stable": bad}}, loadFirstSeen(), false, true)
	if got, _ := os.ReadFile(self); string(got) != "OLD-CONTROL-BINARY" {
		t.Fatal("a sha mismatch must never install")
	}
}
