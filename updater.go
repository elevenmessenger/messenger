package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// The box-side auto-updater: `lchat update run`, fired hourly by
// lchat-update.timer (root — it stages binaries and restarts units, like
// lchat-control). One pass reads the signed channel feed (release.go), asks
// each instance what its admin chose (GET /api/update-prefs over the unix
// socket — instances are sandboxed and can't update themselves), then
// downloads/stages/applies per those prefs, reusing the exact deploy dance
// (deployHostVersion: repoint → restart → health-check → auto-rollback).
// It shares the deploy flock with `deploy`/`rollback`, so a timer firing
// mid-operator-deploy waits its turn (fails fast, next tick retries).
//
// Trust + anti-replay: the manifest is Ed25519-verified, binaries are hashed
// against the signed sha256, and the last accepted generated_at is persisted —
// a replayed stale feed is refused, so nobody can downgrade the fleet by
// re-serving an old (validly signed) manifest. See docs/server-releases.md.

func incomingDir() string { return filepath.Join(optDir, "incoming") }

// manifestStampPath persists the newest generated_at ever accepted.
func manifestStampPath() string { return filepath.Join(optDir, "manifest-stamp") }

func readManifestStamp() time.Time {
	raw, err := os.ReadFile(manifestStampPath())
	if err != nil {
		return time.Time{}
	}
	t, err := time.Parse(time.RFC3339, strings.TrimSpace(string(raw)))
	if err != nil {
		return time.Time{}
	}
	return t
}

func writeManifestStamp(t time.Time) error {
	return os.WriteFile(manifestStampPath(), []byte(t.Format(time.RFC3339)+"\n"), 0o644)
}

// fetchReleaseManifest downloads and signature-verifies the channel feed.
// Shared with the instance-side availability checker (updatecheck.go).
func fetchReleaseManifest(url string) (*releaseManifest, error) {
	pub, err := releasePubKey()
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 2 * time.Minute}
	resp, err := client.Get(url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("fetch manifest: %s", resp.Status)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	return verifyReleaseManifest(pub, raw)
}

// updatePrefs is what an instance's admin chose (GET /api/update-prefs).
type updatePrefs struct {
	AutoUpdate   bool   `json:"auto_update"`
	AutoDownload bool   `json:"auto_download"`
	Channel      string `json:"channel"`
}

// fetchUpdatePrefs reads an instance's prefs over its unix socket. A binary
// too old to have the endpoint 404s — that means the defaults (on/on/stable),
// which is exactly how a pre-feature fleet adopts auto-updating.
func fetchUpdatePrefs(socket string) (updatePrefs, error) {
	defaults := updatePrefs{AutoUpdate: true, AutoDownload: true, Channel: "stable"}
	client := unixHTTPClient(socket)
	resp, err := client.Get("http://lchat/api/update-prefs")
	if err != nil {
		return defaults, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return defaults, nil
	}
	if resp.StatusCode != http.StatusOK {
		return defaults, fmt.Errorf("update-prefs: %s", resp.Status)
	}
	var p updatePrefs
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<16)).Decode(&p); err != nil {
		return defaults, err
	}
	if !validChannel(p.Channel) {
		p.Channel = "stable"
	}
	return p, nil
}

// downloadReleaseBinary fetches a release into the incoming dir and refuses
// anything whose sha256 doesn't match the signed manifest entry. Returns the
// temp path; the caller stages it and removes the temp.
func downloadReleaseBinary(e releaseEntry) (string, error) {
	if err := os.MkdirAll(incomingDir(), 0o755); err != nil {
		return "", err
	}
	f, err := os.CreateTemp(incomingDir(), "dl-")
	if err != nil {
		return "", err
	}
	defer f.Close()
	fail := func(err error) (string, error) {
		os.Remove(f.Name())
		return "", err
	}
	client := &http.Client{Timeout: 10 * time.Minute}
	resp, err := client.Get(e.URL)
	if err != nil {
		return fail(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fail(fmt.Errorf("download %s: %s", e.Version, resp.Status))
	}
	h := sha256.New()
	if _, err := io.Copy(io.MultiWriter(f, h), resp.Body); err != nil {
		return fail(err)
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != e.SHA256 {
		return fail(fmt.Errorf("download %s: sha256 mismatch (refusing to stage)", e.Version))
	}
	return f.Name(), nil
}

// ensureVersionStaged makes a manifest entry's binary available in the version
// store, downloading it if needed. Idempotent across hosts in one pass.
func ensureVersionStaged(e releaseEntry) error {
	if _, err := os.Stat(versionBinPath(e.Version)); err == nil {
		return nil
	}
	tmp, err := downloadReleaseBinary(e)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	return stageVersion(tmp, e.Version)
}

// updatePass is one full check-and-apply sweep, split from runUpdateRun so
// tests drive it directly (die()-free: per-host problems log and continue —
// an unreachable instance must not strand the rest of the fleet unchecked).
func updatePass(reg *Registry, unitTmpl string, dryRun bool) error {
	m, err := fetchReleaseManifest(releaseManifestURL)
	if err != nil {
		// No feed is a normal state (the releases repo may not exist yet, or
		// the box is offline) — never an error exit the timer would flap on.
		fmt.Printf("update: no usable manifest (%v) — nothing to do\n", err)
		return nil
	}
	if last := readManifestStamp(); m.GeneratedAt.Before(last) {
		return fmt.Errorf("manifest generated_at %s is older than the last accepted %s — refusing a replayed feed",
			m.GeneratedAt.Format(time.RFC3339), last.Format(time.RFC3339))
	}
	if !dryRun {
		if err := writeManifestStamp(m.GeneratedAt); err != nil {
			return fmt.Errorf("record manifest stamp: %v", err)
		}
	}

	routes, err := reg.list()
	if err != nil {
		return err
	}
	// A version that failed its health check on one host isn't tried on the
	// next this pass — one bad build shouldn't bounce every instance in turn.
	poisoned := map[string]bool{}
	for _, rt := range routes {
		if rt.Kind != "instance" {
			continue
		}
		if rt.Status != "ready" {
			fmt.Printf("  %s: skipped (status %s)\n", rt.Host, rt.Status)
			continue
		}
		prefs, err := fetchUpdatePrefs(rt.Socket)
		if err != nil {
			fmt.Printf("  %s: unreachable (%v) — skipped\n", rt.Host, err)
			continue
		}
		e, ok := m.Channels[prefs.Channel]
		if !ok {
			fmt.Printf("  %s: channel %s has no release yet\n", rt.Host, prefs.Channel)
			continue
		}
		cur, _ := liveVersion(rt.Host)
		if cur == e.Version {
			continue // up to date — stay quiet on the hourly tick
		}
		if !prefs.AutoDownload && !prefs.AutoUpdate {
			fmt.Printf("  %s: %s available on %s (downloads off — admin's call)\n", rt.Host, e.Version, prefs.Channel)
			continue
		}
		if dryRun {
			fmt.Printf("  %s: would update %s -> %s (%s)\n", rt.Host, cur, e.Version, prefs.Channel)
			continue
		}
		if err := ensureVersionStaged(e); err != nil {
			fmt.Printf("  %s: %v\n", rt.Host, err)
			continue
		}
		if !prefs.AutoUpdate {
			fmt.Printf("  %s: %s downloaded and staged (auto-update off — apply with `lchat deploy %s --version %s`)\n",
				rt.Host, e.Version, rt.Host, e.Version)
			continue
		}
		if poisoned[e.Version] {
			fmt.Printf("  %s: skipping %s (failed health check on another instance this pass)\n", rt.Host, e.Version)
			continue
		}
		rtCopy := rt
		changed, err := deployHostVersion(reg, &rtCopy, unitTmpl+rt.Host, e.Version)
		if err != nil {
			poisoned[e.Version] = true
			fmt.Printf("  %s: update to %s failed: %v\n", rt.Host, e.Version, err)
			continue
		}
		if changed {
			fmt.Printf("  %s: updated %s -> %s (%s)\n", rt.Host, cur, e.Version, prefs.Channel)
		}
	}
	if !dryRun {
		gcVersions(reg, m)
	}
	return nil
}

// gcVersions prunes version-store dirs nothing references anymore: kept are
// every route's current + previous version, every channel head, the control
// binary's own build, and whatever any live symlink points at (belt and
// braces — the symlinks are what units actually exec). Without this, hourly
// edge updates would grow /opt/lchat/versions without bound on a box that
// enforces a free-disk floor. Leftover crashed downloads are swept too.
func gcVersions(reg *Registry, m *releaseManifest) {
	keep := map[string]bool{buildVersion: true}
	routes, err := reg.list()
	if err != nil {
		return
	}
	for _, rt := range routes {
		keep[rt.Version], keep[rt.PrevVersion] = true, true
	}
	if m != nil {
		for _, e := range m.Channels {
			keep[e.Version] = true
		}
	}
	if links, err := os.ReadDir(liveDir()); err == nil {
		for _, l := range links {
			if v, err := liveVersion(l.Name()); err == nil {
				keep[v] = true
			}
		}
	}
	entries, err := os.ReadDir(versionsDir())
	if err != nil {
		return
	}
	for _, en := range entries {
		if !en.IsDir() || keep[en.Name()] {
			continue
		}
		if err := os.RemoveAll(filepath.Join(versionsDir(), en.Name())); err == nil {
			fmt.Printf("  pruned unused version %s\n", en.Name())
		}
	}
	// Our downloads are temp-then-removed; a surviving dl-* file is a crashed
	// pass. (Operator-scp'd files in incoming/ are left alone.)
	if files, err := os.ReadDir(incomingDir()); err == nil {
		for _, f := range files {
			if strings.HasPrefix(f.Name(), "dl-") {
				_ = os.Remove(filepath.Join(incomingDir(), f.Name()))
			}
		}
	}
}

// runUpdate: `lchat update run|status` — the auto-updater CLI.
func runUpdate(args []string) {
	if len(args) == 0 {
		die("update: subcommand required: run | status")
	}
	switch args[0] {
	case "run":
		runUpdateRun(args[1:])
	case "status":
		runUpdateStatus(args[1:])
	default:
		die("update: unknown subcommand %q (run | status)", args[0])
	}
}

func runUpdateRun(args []string) {
	fs := flag.NewFlagSet("update run", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	unitTmpl := fs.String("unit", envOr("LCHAT_UNIT", "lchat@"), "systemd instance unit template prefix")
	dryRun := fs.Bool("dry-run", false, "report what would change without staging or restarting anything")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	unlock, err := acquireDeployLock()
	if err != nil {
		die("update: %v", err)
	}
	defer unlock()

	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("update: open registry: %v", err)
	}
	if err := updatePass(reg, *unitTmpl, *dryRun); err != nil {
		die("update: %v", err)
	}
}

// runUpdateStatus prints where every instance stands relative to its channel.
func runUpdateStatus(args []string) {
	fs := flag.NewFlagSet("update status", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("update: open registry: %v", err)
	}
	routes, err := reg.list()
	if err != nil {
		die("update: %v", err)
	}
	m, merr := fetchReleaseManifest(releaseManifestURL)

	fmt.Printf("%-34s %-8s %-8s %-12s %s\n", "HOST", "CHANNEL", "AUTO", "CURRENT", "AVAILABLE")
	for _, rt := range routes {
		if rt.Kind != "instance" {
			continue
		}
		channel, auto := "?", "?"
		if prefs, err := fetchUpdatePrefs(rt.Socket); err == nil {
			channel = prefs.Channel
			switch {
			case prefs.AutoDownload && prefs.AutoUpdate:
				auto = "dl+upd"
			case prefs.AutoDownload:
				auto = "dl"
			case prefs.AutoUpdate:
				auto = "upd"
			default:
				auto = "off"
			}
		}
		cur, _ := liveVersion(rt.Host)
		if cur == "" {
			cur = "-"
		}
		avail := "-"
		if m != nil {
			if e, ok := m.Channels[channel]; ok {
				avail = e.Version
				if e.Version == cur {
					avail += " (current)"
				}
			}
		}
		fmt.Printf("%-34s %-8s %-8s %-12s %s\n", rt.Host, channel, auto, cur, avail)
	}
	if merr != nil {
		fmt.Printf("(no manifest: %v)\n", merr)
	}
}
