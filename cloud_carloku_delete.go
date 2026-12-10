package main

// 🤖 Deleting a space on Carloku (docs/cloud-on-carloku.md § Delete and the
// reaper). A space whose label has a settings bundle lives on Carloku, and
// with the provision credential configured its delete goes there: the
// instance record goes (the box stops serving it and keeps its parked copy,
// which is the archive and keeps the hostname taken), then every key in its
// bundle is unset (Carloku has no door to delete a bundle), then its push
// relay token is revoked, then its bot sidecar on the bots app (if it opted
// into AI) is retired. The member delete, the reaper and self-reclaim all
// come through deleteSpace; anything else still goes to controld.

import (
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"

	"lchat/internal/httpjson"
)

// deleteSpace deprovisions one space and reports whether it is gone (deleted
// now, or already gone). onCarloku is the caller's view of which spaces have
// a bundle (one listing per sweep); nil means "look it up".
func (s *cloudServer) deleteSpace(host string, onCarloku map[string]bool) (bool, error) {
	if s.carlokuProv != nil {
		if onCarloku == nil {
			onCarloku = s.carlokuBundles()
		}
		if onCarloku[carlokuLabel(host)] {
			return true, s.carlokuDelete(host)
		}
	}
	status, body, err := s.controlDelete(host, false)
	if err != nil {
		return false, err
	}
	// unknown_host = already gone (an operator removed it).
	if status != http.StatusOK && body["error"] != "unknown_host" {
		msg, _ := body["message"].(string)
		return false, fmt.Errorf("control delete %s: HTTP %d %s", host, status, msg)
	}
	return true, nil
}

// carlokuDelete: the instance first (so nothing serves it), then its bundle
// and push token. Only the instance delete decides success: a bundle left
// with sealed values that no instance reads is inert, and logged.
func (s *cloudServer) carlokuDelete(host string) error {
	if err := s.carlokuProv.deleteInstance(host); err != nil {
		return fmt.Errorf("carloku delete %s: %w", host, err)
	}
	if err := s.carloku.clearBundle(carlokuLabel(host)); err != nil {
		log.Printf("cloud: carloku delete %s: clear bundle: %v (inert; clear it by hand)", host, err)
	}
	s.revokePushTokens(host)
	s.deleteBotSidecar(host)
	log.Printf("cloud: carloku deleted %s (parked copy kept in the fleet bucket)", host)
	return nil
}

// wakeSpace sends one public request to a sleeping Carloku space so it wakes
// and reports its stats a minute later (spacestats.go). The reaper calls it
// for a candidate whose report has gone stale, and decides on a later sweep:
// never a reap on missing data.
func (s *cloudServer) wakeSpace(host string) {
	resp, err := s.spaceClient().Get(s.spaceBase(host) + "/api/version")
	if err != nil {
		log.Printf("cloud: wake %s: %v", host, err)
		return
	}
	io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	resp.Body.Close()
}

// drillReapHandler: POST /api/admin/drill/reap {"host"} — the second half of
// `ops cloud carloku drill`: delete a drill space through the reaper's own
// guards and delete path, whatever its age. Only a space the drill made
// (requester ops-drill) is reachable here. 409 until the space has reported.
func (s *cloudServer) drillReapHandler(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Host string `json:"host"`
	}
	if json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&req) != nil {
		httpjson.ErrorCode(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	host := strings.ToLower(strings.TrimSpace(req.Host))
	id, owned, err := s.db.spaceOwned(drillRequester, drillRequester, host)
	if err != nil {
		httpjson.ErrorCode(w, http.StatusInternalServerError, "reap_failed", "db error")
		return
	}
	if !owned {
		httpjson.ErrorCode(w, http.StatusNotFound, "not_found", "not a drill space")
		return
	}
	st, err := s.spaceStats(id, host)
	if err != nil {
		go s.wakeSpace(host)
		httpjson.ErrorCode(w, http.StatusConflict, "no_report", "the space hasn't reported yet — woken; try again in a minute")
		return
	}
	if st.SetupComplete || st.Members > 1 || st.HasContent {
		httpjson.ErrorCode(w, http.StatusConflict, "in_use", "the reaper's guards keep this space (set up, joined, or has content)")
		return
	}
	gone, err := s.deleteSpace(host, nil)
	if err != nil || !gone {
		log.Printf("cloud: drill reap %s: %v", host, err)
		httpjson.ErrorCode(w, http.StatusBadGateway, "reap_failed", "delete failed")
		return
	}
	if err := s.db.deleteSpaceByID(id); err != nil {
		log.Printf("cloud: drill reap ledger delete %s: %v", host, err)
	}
	log.Printf("cloud: drill reaped %s (id %d)", host, id)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "host": host})
}
