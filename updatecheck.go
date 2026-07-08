package main

import (
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"
)

// Instance-side update awareness. The instance never applies updates itself —
// it runs sandboxed and can't restart anything; the box updater (`lchat update
// run`, root) does the staging and swapping. The instance's two jobs here:
//
//   - Tell the box updater what the admin chose: GET /api/update-prefs (read
//     over the instance's unix socket, like the deploy health checks). Un-authed
//     by design — it reveals less than the already-public /api/version build id,
//     and an old binary 404ing means "defaults" (auto-update on, stable).
//   - Know whether its channel has something newer, so the admin console can
//     say "a new version is available" — a periodic fetch+verify of the signed
//     release manifest (release.go), surfaced through GET /api/admin/settings.
//     A fetch failure just leaves the last result stale; nothing acts on it.

// updateState is the last verified manifest fetch, guarded by mu — written by
// the checker goroutine, read by getSettings.
type updateState struct {
	mu        sync.Mutex
	manifest  *releaseManifest
	checkedAt time.Time
}

// getUpdatePrefs reports the admin's update settings to the box updater.
func (s *Server) getUpdatePrefs(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"auto_update":   s.db.updateAuto(),
		"auto_download": s.db.updateDownload(),
		"channel":       s.db.updateChannel(),
	})
}

// runUpdateChecker refreshes the availability info: once shortly after boot
// (so a fresh admin console isn't blank for hours), then every 6h. The box
// updater runs its own checks; this one is display-only, so failures are
// logged by the caller of checkForUpdate and otherwise ignored.
func (s *Server) runUpdateChecker() {
	time.Sleep(time.Minute)
	for {
		_ = s.checkForUpdate()
		time.Sleep(6 * time.Hour)
	}
}

// checkForUpdate fetches and verifies the release manifest, keeping the whole
// channel map — so an admin switching channels sees that channel's version
// immediately, without waiting for the next fetch.
func (s *Server) checkForUpdate() error {
	pub, err := releasePubKey()
	if err != nil {
		return err
	}
	client := &http.Client{Timeout: 30 * time.Second}
	resp, err := client.Get(releaseManifestURL)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("fetch manifest: %s", resp.Status)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return err
	}
	m, err := verifyReleaseManifest(pub, raw)
	if err != nil {
		return err
	}
	s.upd.mu.Lock()
	s.upd.manifest, s.upd.checkedAt = m, time.Now()
	s.upd.mu.Unlock()
	return nil
}

// updateInfo is the availability block getSettings serves the admin consoles:
// what we run, what the tracked channel offers, and how fresh that knowledge is.
func (s *Server) updateInfo() map[string]any {
	info := map[string]any{"build": buildVersion}
	s.upd.mu.Lock()
	m, checkedAt := s.upd.manifest, s.upd.checkedAt
	s.upd.mu.Unlock()
	if m == nil {
		return info // no successful check yet — the console shows just the build
	}
	info["checked_at"] = checkedAt.Unix()
	if e, ok := m.Channels[s.db.updateChannel()]; ok {
		info["available_version"] = e.Version
		info["available_notes"] = e.Notes
	}
	return info
}
