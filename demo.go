package main

// Demo spaces, slice 1 (docs/demo-spaces.md): the ledger tier, the
// unconditional TTL reap, and no-backups-by-construction. A demo is a real
// instance anyone will be able to try without an account, reaped 24 hours
// after creation no matter what's in it — the death is the contract, disclosed
// at birth.
//
// This slice ships DARK: nothing sends kind=demo yet (home doesn't offer it,
// and the whole path answers demo_unavailable unless LCHAT_DEMO_TTL_HOURS is
// set). The abuse gates that make the path safe to expose — per-IP semaphore +
// cooldown in home, adaptive proof-of-work — are the next slice; the only
// gates here are the live-demo cap and the shared creates_log budget, enough
// to bound the dark path.
//
// No backups is structural, not configured away: controld forces
// Hibernate=false for a demo create, so a demo is never activator-managed —
// no S3 lease, no litestream replica, no parked prefix, ever (the request-cost
// class #836 killed stays killed). The price is that a demo holds a
// materialized slot for its 24h life; the live-demo cap bounds how many. And
// the reap DISCARDS instead of archiving to /data/trash — the one deliberate
// exception to archive-everything, safe because the 24h death was disclosed
// from the first second.

import (
	"log"
	"net/http"
	"time"
)

// createDemoSpace is createSpaceHandler's kind=demo branch: no quota, no
// self-reclaim — a demo's bounds are its own cap and its TTL.
func (s *cloudServer) createDemoSpace(w http.ResponseWriter, callerID, requester string) {
	if s.demoTTL <= 0 {
		writeControlErr(w, http.StatusNotImplemented, "demo_unavailable", "demo spaces aren't offered here")
		return
	}
	n, err := s.db.countDemos()
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "create_failed", "db error")
		return
	}
	if n >= s.demoMaxLive {
		writeControlErr(w, http.StatusServiceUnavailable, "demo_busy",
			"every demo slot is taken right now — they free up quickly, try again in a few minutes")
		return
	}

	id, err := s.db.allocateDemoSpace(callerID, requester)
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "create_failed", "db error")
		return
	}
	slug, err := spaceSlug(id)
	if err != nil {
		s.db.deleteSpaceByID(id)
		writeControlErr(w, http.StatusInternalServerError, "create_failed", "address generation failed")
		return
	}
	host := slug + "." + s.baseDomain

	status, body, err := s.controlCreate(host, entDemo)
	if err != nil {
		s.db.deleteSpaceByID(id)
		log.Printf("cloud: control call for demo %s: %v", host, err)
		writeControlErr(w, http.StatusBadGateway, "create_failed", "the box's control daemon is unreachable")
		return
	}
	switch {
	case status == http.StatusCreated:
		if err := s.db.finalizeSpace(id, host); err != nil {
			log.Printf("cloud: ledger finalize for demo %s (id %d) failed: %v", host, id, err)
		}
		log.Printf("cloud: created demo %s (id %d, caller %.8s…, dies in %s)", host, id, callerID, s.demoTTL)
		s.pushQuota(id, host, entDemo, "") // the tiny demo cap (no-op unless configured)
		writeJSON(w, http.StatusCreated, map[string]any{
			"host":       host,
			"url":        body["url"],
			"setup_link": body["setup_link"],
			"kind":       entDemo,
			"expires_at": time.Now().Add(s.demoTTL).Unix(),
		})
	case status == http.StatusServiceUnavailable:
		s.db.deleteSpaceByID(id)
		writeControlErr(w, http.StatusServiceUnavailable, "at_capacity", spaceUnavailableMsg)
	default:
		s.db.deleteSpaceByID(id)
		msg, _ := body["message"].(string)
		log.Printf("cloud: control create demo %s: HTTP %d %s", host, status, msg)
		writeControlErr(w, http.StatusBadGateway, "create_failed", "space creation failed")
	}
}

// demoReapLoop sweeps expired demos. Hourly and separate from the main
// reaper's (default 6h) cadence: the countdown banner promises "24 hours", so
// the overshoot should be minutes-to-an-hour, not a workday.
func (s *cloudServer) demoReapLoop() {
	if s.demoTTL <= 0 {
		return
	}
	mode := ""
	if s.reapDryRun {
		mode = " (dry-run — logs only, deletes nothing)"
	}
	log.Printf("cloud: demo reaper on%s — demos die %s after creation, swept hourly, discarded (no trash archive)", mode, s.demoTTL)
	for {
		s.demoReapOnce(time.Now())
		time.Sleep(time.Hour)
	}
}

// demoReapOnce deletes every demo past its TTL. UNCONDITIONALLY — no stats
// call, no guards: content does not protect a demo (deliberate inversion of
// the main reaper's three guards, per docs/demo-spaces.md — the death was
// disclosed at birth and on a countdown banner ever since). The scope is
// bounded by construction: the query selects entitlement='demo' only, so the
// worst a bug here can cost is demos dying early. Data is discarded, not
// archived (the demo contract's one exception to archive-everything).
func (s *cloudServer) demoReapOnce(now time.Time) (reaped int) {
	cutoff := now.Add(-s.demoTTL).Unix()
	cands, err := s.db.demosPastTTL(cutoff)
	if err != nil {
		log.Printf("cloud: demo reaper: ledger query: %v", err)
		return 0
	}
	for _, c := range cands {
		if s.reapDryRun {
			log.Printf("cloud: demo reaper: WOULD discard %s (id %d)", c.Host, c.ID)
			continue
		}
		// A pending row (create died between allocate and finalize) holds a
		// demo slot with no instance behind it — ledger-only cleanup.
		if c.Host == "" {
			if err := s.db.deleteSpaceByID(c.ID); err != nil {
				log.Printf("cloud: demo reaper: ledger delete pending id %d: %v", c.ID, err)
			}
			continue
		}
		status, body, err := s.controlDelete(c.Host, true)
		if err != nil {
			log.Printf("cloud: demo reaper: delete %s failed: %v", c.Host, err)
			continue
		}
		// unknown_host = already gone (an operator removed it); still clear the row.
		if status != http.StatusOK && body["error"] != "unknown_host" {
			log.Printf("cloud: demo reaper: delete %s: HTTP %d", c.Host, status)
			continue
		}
		if err := s.db.deleteSpaceByID(c.ID); err != nil {
			log.Printf("cloud: demo reaper: ledger delete %s (id %d): %v", c.Host, c.ID, err)
		}
		log.Printf("cloud: demo reaper: discarded expired demo %s (id %d, lived its %s)", c.Host, c.ID, s.demoTTL)
		reaped++
	}
	return reaped
}
