package main

// 🤖 What cloud needs to run without the router box's control daemon
// (docs/cloud-on-carloku.md § Create and delete): controld is optional, the
// capacity cap moves from controld into cloud's own ledger, JSON-valued env
// has a base64 form a Carloku bundle can carry, and the sweeps can be driven
// by `carlos schedule` instead of in-process timers.

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"lchat/internal/httpjson"
	"lchat/internal/tokens"
)

// errNoControl: this cloud runs without a control daemon (no control token),
// so a controld-only operation can't happen here. Every caller already
// treats a control error as "skip / try later", never as a reap or a create.
var errNoControl = errors.New("no control daemon configured for this cloud")

// controlDo sends one request to controld, or refuses when there is none.
func (s *cloudServer) controlDo(req *http.Request) (*http.Response, error) {
	if s.control == nil {
		return nil, errNoControl
	}
	return s.control.Do(req)
}

// envJSON reads a JSON-valued setting: NAME as is, else NAME_B64 decoded.
// A Carloku bundle refuses quotes and backslashes in a value (they don't
// survive an EnvironmentFile), so a JSON value travels there base64-encoded.
// Both set is a mistake worth stopping on, not a silent pick.
func envJSON(name string) (string, error) {
	raw, b64 := os.Getenv(name), strings.TrimSpace(os.Getenv(name+"_B64"))
	switch {
	case b64 == "":
		return raw, nil
	case raw != "":
		return "", fmt.Errorf("both %s and %s_B64 are set; keep one", name, name)
	}
	b, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return "", fmt.Errorf("%s_B64: not base64: %v", name, err)
	}
	return string(b), nil
}

// provision is the one door every create path goes through (regular, the
// pay-first drain). It holds the capacity cap that used to be controld's:
// LCHAT_CLOUD_MAX_SPACES counts every ledger row, the caller's just-allocated
// pending row included, so the cap is reached when the count exceeds it.
// Answers in controlCreate's shape, so callers map a 503 to at_capacity.
func (s *cloudServer) provision(id int64, host, entitlement, name string) (int, map[string]any, error) {
	if s.creationPaused {
		log.Printf("cloud: creation paused — refusing %s", host)
		return http.StatusServiceUnavailable, map[string]any{"error": "at_capacity"}, nil
	}
	return s.provisionUnpaused(id, host, entitlement, name)
}

// provisionUnpaused is provision past the pause switch: the admin drill.
func (s *cloudServer) provisionUnpaused(id int64, host, entitlement, name string) (int, map[string]any, error) {
	if s.maxSpaces > 0 {
		n, err := s.db.countSpaces()
		if err != nil {
			return 0, nil, err
		}
		if n > s.maxSpaces {
			log.Printf("cloud: at the space cap (%d rows, LCHAT_CLOUD_MAX_SPACES=%d) — refusing %s", n, s.maxSpaces, host)
			return http.StatusServiceUnavailable, map[string]any{"error": "at_capacity"}, nil
		}
	}
	if s.carlokuProv != nil {
		return s.provisionCarloku(id, host, entitlement, name)
	}
	return s.controlCreate(host, entitlement, name)
}

// ---- scheduled jobs ------------------------------------------------------------

// cloudJobs serializes each sweep, so a scheduled POST and the in-process
// loop (or two overlapping POSTs) never run the same sweep twice at once.
type cloudJobs struct {
	reap, meter, demo sync.Mutex
}

// runJob runs one sweep unless it is already running; false = skipped.
func runJob(mu *sync.Mutex, sweep func()) bool {
	if !mu.TryLock() {
		return false
	}
	defer mu.Unlock()
	sweep()
	return true
}

func (s *cloudServer) reapJob()  { runJob(&s.jobs.reap, func() { s.reapOnce(time.Now()) }) }
func (s *cloudServer) meterJob() { runJob(&s.jobs.meter, func() { s.meterOnce() }) }
func (s *cloudServer) demoJob()  { runJob(&s.jobs.demo, func() { s.demoReapOnce(time.Now()) }) }

// jobsHandler answers `carlos schedule`'s POST /jobs/{name}: authenticated by
// CARLOS_ADMIN_TOKEN (the platform presents it as a bearer), answered at once
// (202) with the sweep run in the background, so a slow sweep never holds the
// platform's request open. A sweep that is off by config stays off: the job
// checks the same knobs as its loop.
func (s *cloudServer) jobsHandler(w http.ResponseWriter, r *http.Request) {
	got := sha256.Sum256([]byte(tokens.Bearer(r)))
	if s.jobsTokenHash == ([32]byte{}) || subtle.ConstantTimeCompare(got[:], s.jobsTokenHash[:]) != 1 {
		httpjson.ErrorCode(w, http.StatusUnauthorized, "unauthorized", "bad or missing platform token")
		return
	}
	var job func()
	switch r.PathValue("name") {
	case "reap":
		if s.reapAfter <= 0 {
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "detail": "reaper off"})
			return
		}
		job = s.reapJob
	case "meter":
		job = s.meterJob
	case "demo":
		if s.demoTTL <= 0 {
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "detail": "demos off"})
			return
		}
		job = s.demoJob
	default:
		httpjson.ErrorCode(w, http.StatusNotFound, "not_found", "no such job")
		return
	}
	go job()
	writeJSON(w, http.StatusAccepted, map[string]any{"ok": true})
}
