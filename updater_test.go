package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// startFakeInstance serves /api/update-prefs + /api/version on a real unix
// socket. Its reported build follows the host's live symlink — so pointLive +
// a stubbed systemctl restart looks exactly like a real swap to
// waitHealthyVersion. prefsCode 404 simulates a pre-feature binary; brokenVer
// (if set) makes that version report a wrong build, forcing the rollback path.
func startFakeInstance(t *testing.T, host string, prefsCode int, prefs updatePrefs, brokenVer string) string {
	t.Helper()
	// Short base dir: unix socket paths have a ~104-char limit on darwin.
	dir, err := os.MkdirTemp("", "lch")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	socket := filepath.Join(dir, host+".sock")

	mux := http.NewServeMux()
	mux.HandleFunc("/api/update-prefs", func(w http.ResponseWriter, r *http.Request) {
		if prefsCode != http.StatusOK {
			http.Error(w, "no such endpoint", prefsCode)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"auto_update": prefs.AutoUpdate, "auto_download": prefs.AutoDownload, "channel": prefs.Channel, "pin": prefs.Pin,
		})
	})
	mux.HandleFunc("/api/version", func(w http.ResponseWriter, r *http.Request) {
		v, _ := liveVersion(host)
		if brokenVer != "" && v == brokenVer {
			v = "borked"
		}
		writeJSON(w, http.StatusOK, map[string]any{"build": v})
	})

	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: mux}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return socket
}

// startFeed signs entries into a manifest and serves it (plus each version's
// binary bytes) from a loopback server, swapping in a test trust root.
func startFeed(t *testing.T, binaries map[string]string) (*httptest.Server, func(channels map[string]string)) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var wrapper []byte
	mux := http.NewServeMux()
	mux.HandleFunc("/manifest.json", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		w.Write(wrapper)
	})
	mux.HandleFunc("/bin/", func(w http.ResponseWriter, r *http.Request) {
		ver := strings.TrimPrefix(r.URL.Path, "/bin/")
		w.Write([]byte(binaries[ver]))
	})
	// Each version's arm64 build is distinct bytes, so a test can prove the
	// right arch was staged.
	mux.HandleFunc("/arm/", func(w http.ResponseWriter, r *http.Request) {
		ver := strings.TrimPrefix(r.URL.Path, "/arm/")
		w.Write([]byte(binaries[ver] + "@arm64"))
	})
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)

	oldKey, oldURL := releasePubKeyB64, releaseManifestURL
	releasePubKeyB64 = base64.StdEncoding.EncodeToString(pub)
	releaseManifestURL = ts.URL + "/manifest.json"
	t.Cleanup(func() { releasePubKeyB64, releaseManifestURL = oldKey, oldURL })

	// Pin the box arch so feed tests are deterministic on any dev machine
	// (an arm64 Mac would otherwise resolve the arm64 variant everywhere);
	// arch-specific tests override AFTER calling startFeed.
	prevArch := updaterArch
	updaterArch = "amd64"
	t.Cleanup(func() { updaterArch = prevArch })

	setChannels := func(channels map[string]string) {
		m := &releaseManifest{Channels: map[string]releaseEntry{}}
		for ch, ver := range channels {
			sum := sha256.Sum256([]byte(binaries[ver]))
			armSum := sha256.Sum256([]byte(binaries[ver] + "@arm64"))
			m.Channels[ch] = releaseEntry{
				Version:     ver,
				URL:         ts.URL + "/bin/" + ver,
				SHA256:      hex.EncodeToString(sum[:]),
				ARM64URL:    ts.URL + "/arm/" + ver,
				ARM64SHA256: hex.EncodeToString(armSum[:]),
			}
		}
		w, err := signReleaseManifest(priv, m)
		if err != nil {
			t.Fatal(err)
		}
		mu.Lock()
		wrapper = w
		mu.Unlock()
	}
	return ts, setChannels
}

// stubSystemctl records unit restarts and leaves the "restart" to the fake
// instance's symlink-following /api/version.
func stubSystemctl(t *testing.T) *[]string {
	t.Helper()
	var calls []string
	prev := systemctl
	systemctl = func(args ...string) error {
		calls = append(calls, strings.Join(args, " "))
		return nil
	}
	t.Cleanup(func() { systemctl = prev })
	return &calls
}

func seedInstance(t *testing.T, reg *Registry, host, socket, ver string) {
	t.Helper()
	src := filepath.Join(t.TempDir(), "old")
	writeFakeBinary(t, src, "old-binary-"+ver)
	if err := stageVersion(src, ver); err != nil {
		t.Fatal(err)
	}
	if err := pointLive(host, ver); err != nil {
		t.Fatal(err)
	}
	if err := reg.upsert(Route{Host: host, Kind: "instance", Status: "ready", Socket: socket, Version: ver}); err != nil {
		t.Fatal(err)
	}
}

func TestUpdatePassAppliesPerPrefs(t *testing.T) {
	withTempOpt(t)
	calls := stubSystemctl(t)
	shrink := deployHealthTimeout
	deployHealthTimeout = 2 * time.Second
	t.Cleanup(func() { deployHealthTimeout = shrink })

	_, setChannels := startFeed(t, map[string]string{
		"new1234":  "new-binary-content",
		"beta5555": "beta-binary-content",
	})
	setChannels(map[string]string{"stable": "new1234", "beta": "beta5555"})

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}

	// h1: defaults-by-404 (old binary) — updates to stable.
	// h2: auto-update off — downloaded + staged, never restarted.
	// h3: everything off, beta channel — beta's binary must not even download.
	// h4: explicit on/on/stable — updates.
	s1 := startFakeInstance(t, "h1.example.com", http.StatusNotFound, updatePrefs{}, "")
	s2 := startFakeInstance(t, "h2.example.com", http.StatusOK, updatePrefs{AutoUpdate: false, AutoDownload: true, Channel: "stable"}, "")
	s3 := startFakeInstance(t, "h3.example.com", http.StatusOK, updatePrefs{AutoUpdate: false, AutoDownload: false, Channel: "beta"}, "")
	s4 := startFakeInstance(t, "h4.example.com", http.StatusOK, updatePrefs{AutoUpdate: true, AutoDownload: true, Channel: "stable"}, "")
	seedInstance(t, reg, "h1.example.com", s1, "old1111")
	seedInstance(t, reg, "h2.example.com", s2, "old1111")
	seedInstance(t, reg, "h3.example.com", s3, "old1111")
	seedInstance(t, reg, "h4.example.com", s4, "old1111")

	if err := updatePass(reg, "lchat@", false); err != nil {
		t.Fatalf("updatePass: %v", err)
	}

	assertLive := func(host, want string) {
		t.Helper()
		if v, _ := liveVersion(host); v != want {
			t.Errorf("%s live version = %q, want %q", host, v, want)
		}
	}
	assertLive("h1.example.com", "new1234")
	assertLive("h2.example.com", "old1111") // staged only
	assertLive("h3.example.com", "old1111")
	assertLive("h4.example.com", "new1234")

	// h2's chosen build is staged and byte-exact; h3's channel never downloaded.
	staged, err := os.ReadFile(versionBinPath("new1234"))
	if err != nil || string(staged) != "new-binary-content" {
		t.Fatalf("staged binary = %q, %v", staged, err)
	}
	if _, err := os.Stat(versionBinPath("beta5555")); !os.IsNotExist(err) {
		t.Fatal("beta5555 was downloaded despite downloads off")
	}

	// Registry recorded the moves (and only the moves).
	rt, _ := reg.get("h1.example.com")
	if rt.Version != "new1234" || rt.PrevVersion != "old1111" {
		t.Fatalf("h1 registry = %s/%s", rt.Version, rt.PrevVersion)
	}
	rt, _ = reg.get("h2.example.com")
	if rt.Version != "old1111" {
		t.Fatalf("h2 registry = %s", rt.Version)
	}

	// Two instances moved (h1, h4); each restarts the instance and then its bot
	// sidecar so the bot tracks the new version (restartBotSidecar). Four calls,
	// no more — h2 (download-only) and h3 (downloads off) never restart.
	got := strings.Join(*calls, "; ")
	for _, want := range []string{
		"restart lchat@h1.example.com", "try-restart lchat-bot@h1.example.com",
		"restart lchat@h4.example.com", "try-restart lchat-bot@h4.example.com",
	} {
		if !strings.Contains(got, want) {
			t.Fatalf("missing %q in systemctl calls = %v", want, *calls)
		}
	}
	if len(*calls) != 4 {
		t.Fatalf("systemctl calls = %v", *calls)
	}

	// The pass recorded the manifest stamp for anti-replay.
	if readManifestStamp().IsZero() {
		t.Fatal("manifest stamp not written")
	}
}

func TestUpdatePassRollsBackAndPoisons(t *testing.T) {
	withTempOpt(t)
	calls := stubSystemctl(t)
	shrink := deployHealthTimeout
	deployHealthTimeout = 500 * time.Millisecond
	t.Cleanup(func() { deployHealthTimeout = shrink })

	_, setChannels := startFeed(t, map[string]string{"bad9999": "does-not-boot"})
	setChannels(map[string]string{"stable": "bad9999"})

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	// Both instances report "borked" while on bad9999 → health check fails.
	s1 := startFakeInstance(t, "h1.example.com", http.StatusNotFound, updatePrefs{}, "bad9999")
	s2 := startFakeInstance(t, "h2.example.com", http.StatusNotFound, updatePrefs{}, "bad9999")
	seedInstance(t, reg, "h1.example.com", s1, "old1111")
	seedInstance(t, reg, "h2.example.com", s2, "old1111")

	if err := updatePass(reg, "lchat@", false); err != nil {
		t.Fatalf("updatePass: %v", err)
	}

	// h1 tried, failed, rolled back; h2 was spared (the version is poisoned).
	for _, host := range []string{"h1.example.com", "h2.example.com"} {
		if v, _ := liveVersion(host); v != "old1111" {
			t.Errorf("%s live version = %q, want rollback to old1111", host, v)
		}
		rt, _ := reg.get(host)
		if rt.Version != "old1111" {
			t.Errorf("%s registry version = %q", host, rt.Version)
		}
	}
	// h1: restart onto bad + rollback restart = 2 calls; h2: none.
	if len(*calls) != 2 || strings.Contains(strings.Join(*calls, ";"), "h2.example.com") {
		t.Fatalf("systemctl calls = %v", *calls)
	}
}

func TestUpdatePassRefusesReplayedManifest(t *testing.T) {
	withTempOpt(t)
	stubSystemctl(t)

	_, setChannels := startFeed(t, map[string]string{"new1234": "x"})
	setChannels(map[string]string{"stable": "new1234"})

	// Pretend we've already accepted a manifest from the future.
	if err := writeManifestStamp(time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	if err := updatePass(reg, "lchat@", false); err == nil || !strings.Contains(err.Error(), "replayed") {
		t.Fatalf("want replay refusal, got %v", err)
	}
}

func TestUpdatePassDryRunTouchesNothing(t *testing.T) {
	withTempOpt(t)
	calls := stubSystemctl(t)

	_, setChannels := startFeed(t, map[string]string{"new1234": "content"})
	setChannels(map[string]string{"stable": "new1234"})

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	s1 := startFakeInstance(t, "h1.example.com", http.StatusNotFound, updatePrefs{}, "")
	seedInstance(t, reg, "h1.example.com", s1, "old1111")

	if err := updatePass(reg, "lchat@", true); err != nil {
		t.Fatal(err)
	}
	if v, _ := liveVersion("h1.example.com"); v != "old1111" {
		t.Fatalf("dry-run moved the symlink to %q", v)
	}
	if _, err := os.Stat(versionBinPath("new1234")); !os.IsNotExist(err) {
		t.Fatal("dry-run downloaded/staged a binary")
	}
	if len(*calls) != 0 {
		t.Fatalf("dry-run ran systemctl: %v", *calls)
	}
	if !readManifestStamp().IsZero() {
		t.Fatal("dry-run wrote the manifest stamp")
	}
}

func TestUpdatePassStagesTheRightArch(t *testing.T) {
	withTempOpt(t)
	stubSystemctl(t)

	_, setChannels := startFeed(t, map[string]string{"new1234": "binary-content"})
	setChannels(map[string]string{"stable": "new1234"})
	// After startFeed (which pins amd64): this box is arm64.
	updaterArch = "arm64"

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	s1 := startFakeInstance(t, "h1.example.com", http.StatusNotFound, updatePrefs{}, "")
	seedInstance(t, reg, "h1.example.com", s1, "old1111")

	if err := updatePass(reg, "lchat@", false); err != nil {
		t.Fatal(err)
	}
	staged, err := os.ReadFile(versionBinPath("new1234"))
	if err != nil || string(staged) != "binary-content@arm64" {
		t.Fatalf("arm64 box staged %q, %v — must be the arm64 build", staged, err)
	}
	if v, _ := liveVersion("h1.example.com"); v != "new1234" {
		t.Fatalf("arm64 apply didn't land: live = %q", v)
	}
}

func TestUpdatePassSkipsArchlessRelease(t *testing.T) {
	withTempOpt(t)
	calls := stubSystemctl(t)
	prevArch := updaterArch
	updaterArch = "arm64"
	t.Cleanup(func() { updaterArch = prevArch })

	// A pre-arm64 manifest: flat amd64 fields only. An arm64 box must skip it
	// rather than install the wrong arch.
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		wrapper, _ := signReleaseManifest(priv, &releaseManifest{Channels: map[string]releaseEntry{
			"stable": {Version: "new1234", URL: "https://example.com/lchat", SHA256: strings.Repeat("ab", 32)},
		}})
		w.Write(wrapper)
	}))
	defer feed.Close()
	oldKey, oldURL := releasePubKeyB64, releaseManifestURL
	releasePubKeyB64 = base64.StdEncoding.EncodeToString(pub)
	releaseManifestURL = feed.URL
	t.Cleanup(func() { releasePubKeyB64, releaseManifestURL = oldKey, oldURL })

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	s1 := startFakeInstance(t, "h1.example.com", http.StatusNotFound, updatePrefs{}, "")
	seedInstance(t, reg, "h1.example.com", s1, "old1111")

	if err := updatePass(reg, "lchat@", false); err != nil {
		t.Fatal(err)
	}
	if v, _ := liveVersion("h1.example.com"); v != "old1111" {
		t.Fatalf("arm64 box moved to an amd64-only release: %q", v)
	}
	if _, err := os.Stat(versionBinPath("new1234")); !os.IsNotExist(err) {
		t.Fatal("amd64 binary staged on an arm64 box")
	}
	if len(*calls) != 0 {
		t.Fatalf("restarts on a skipped release: %v", *calls)
	}
}

func TestUpdatePassSkipsPinnedInstance(t *testing.T) {
	withTempOpt(t)
	calls := stubSystemctl(t)

	_, setChannels := startFeed(t, map[string]string{"new1234": "channel-head"})
	setChannels(map[string]string{"stable": "new1234"})

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	// Pinned to a branch build no channel or registry row mentions (the canary
	// case) — while the stable channel points somewhere newer.
	s1 := startFakeInstance(t, "h1.example.com", http.StatusOK,
		updatePrefs{AutoUpdate: true, AutoDownload: true, Channel: "stable", Pin: "pin7777"}, "")
	seedInstance(t, reg, "h1.example.com", s1, "old1111")
	bin := filepath.Join(t.TempDir(), "b")
	writeFakeBinary(t, bin, "canary-build")
	if err := stageVersion(bin, "pin7777"); err != nil {
		t.Fatal(err)
	}

	if err := updatePass(reg, "lchat@", false); err != nil {
		t.Fatal(err)
	}

	// Left alone entirely: no restart, no symlink move, no channel download.
	if len(*calls) != 0 {
		t.Fatalf("pinned instance was touched: %v", *calls)
	}
	if v, _ := liveVersion("h1.example.com"); v != "old1111" {
		t.Fatalf("pinned instance moved to %q", v)
	}
	if _, err := os.Stat(versionBinPath("new1234")); !os.IsNotExist(err) {
		t.Fatal("channel head downloaded for a pinned instance")
	}
	// And its pinned build survived the pass's GC despite being orphaned
	// from the registry/manifest point of view.
	if _, err := os.Stat(versionBinPath("pin7777")); err != nil {
		t.Fatal("GC pruned the pinned version")
	}
}

func TestGCVersionsKeepsEverythingReferenced(t *testing.T) {
	withTempOpt(t)

	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	bin := filepath.Join(t.TempDir(), "b")
	writeFakeBinary(t, bin, "x")
	for _, v := range []string{"cur1", "prev1", "head1", "orphan1", "orphan2", "linked1", "pinned9"} {
		if err := stageVersion(bin, v); err != nil {
			t.Fatal(err)
		}
	}
	reg.upsert(Route{Host: "a.example.com", Kind: "instance", Status: "ready", Version: "cur1", PrevVersion: "prev1"})
	// A live symlink nothing in the registry mentions must still survive.
	if err := pointLive("b.example.com", "linked1"); err != nil {
		t.Fatal(err)
	}
	m := &releaseManifest{Channels: map[string]releaseEntry{"stable": {Version: "head1"}}}

	// pinned9 is referenced only by an instance's pin (keepExtra) — a canary's
	// branch build that no registry row or channel mentions.
	gcVersions(reg, m, []string{"pinned9"})

	for _, keep := range []string{"cur1", "prev1", "head1", "linked1", "pinned9"} {
		if _, err := os.Stat(versionBinPath(keep)); err != nil {
			t.Errorf("gc pruned %s (should be kept)", keep)
		}
	}
	for _, gone := range []string{"orphan1", "orphan2"} {
		if _, err := os.Stat(versionBinPath(gone)); !os.IsNotExist(err) {
			t.Errorf("gc kept %s (should be pruned)", gone)
		}
	}
	// buildVersion ("dev" under test) is always kept — the control binary's own.
	// (No dir staged for it here; just assert gc didn't error on its absence.)
}

func TestPinHostWritesViaAdminAPI(t *testing.T) {
	dir, err := os.MkdirTemp("", "lch")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })

	// pinHost reads the admin token from the instance's EnvironmentFile.
	prevDataDir := instanceDataDir
	instanceDataDir = dir
	t.Cleanup(func() { instanceDataDir = prevDataDir })
	if err := os.WriteFile(filepath.Join(dir, "h1.example.com.env"), []byte("LCHAT_ADMIN_TOKEN=tok123\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	var gotAuth, gotPin string
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/admin/settings", func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		var body struct {
			UpdatePin *string `json:"update_pin"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		if body.UpdatePin != nil {
			gotPin = *body.UpdatePin
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	})
	socket := filepath.Join(dir, "h1.sock")
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: mux}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })

	rt := &Route{Host: "h1.example.com", Kind: "instance", Socket: socket}
	if err := pinHost(rt, "pin7777"); err != nil {
		t.Fatal(err)
	}
	if gotAuth != "Bearer tok123" || gotPin != "pin7777" {
		t.Fatalf("auth %q pin %q", gotAuth, gotPin)
	}
	if err := pinHost(rt, ""); err != nil {
		t.Fatal(err)
	}
	if gotPin != "" {
		t.Fatalf("unpin sent %q", gotPin)
	}
}

func TestAcquireDeployLockExcludes(t *testing.T) {
	withTempOpt(t)
	unlock, err := acquireDeployLock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := acquireDeployLock(); err == nil {
		t.Fatal("second acquire succeeded — deploy and update could interleave")
	}
	unlock()
	unlock2, err := acquireDeployLock()
	if err != nil {
		t.Fatalf("re-acquire after release: %v", err)
	}
	unlock2()
}
