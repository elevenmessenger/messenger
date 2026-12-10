package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"time"

	"lchat/internal/controlapi"
)

// Reclaiming never-claimed spaces.
//
// Self-serve creation hands out a slot against the capacity cap the moment a
// space is made. A space whose admin never completes setup — the setup invite
// expires after 7 days — would otherwise sit there forever, holding a slot and a
// disk. The reaper sweeps the cloud ledger for spaces older than a threshold,
// asks the control daemon whether each was ever set up (see instanceStatus — the
// signal is `setup_complete`, NOT member count), and deprovisions the ones that
// never were. Deprovisioning ARCHIVES to /data/trash (deleteInstance never
// destroys), so a false positive is recoverable; a companion trash purge
// reclaims that archive after a longer window.
//
// Both are opt-in (off unless their env is set) and only ever touch spaces IN
// the cloud ledger — operator-run instances (family.…, home, push, …) are never
// in it, so they can never be candidates.

// ---- the reaper ------------------------------------------------------------------

// controlStats asks the control daemon for a space's stats.
func (s *cloudServer) controlStats(host string) (controlapi.Stats, error) {
	var st controlapi.Stats
	req, err := http.NewRequest("GET", "http://control/instances/"+host+"/stats", nil)
	if err != nil {
		return st, err
	}
	req.Header.Set("Authorization", "Bearer "+s.controlToken)
	resp, err := s.controlDo(req)
	if err != nil {
		return st, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return st, fmt.Errorf("control stats %s: HTTP %d", host, resp.StatusCode)
	}
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		return st, err
	}
	return st, nil
}

// reapLoop sweeps every interval; enabled only when reapAfter>0.
func (s *cloudServer) reapLoop(interval time.Duration) {
	if s.reapAfter <= 0 {
		return
	}
	mode := ""
	if s.reapDryRun {
		mode = " (dry-run — logs only, deletes nothing)"
	}
	log.Printf("cloud: reaper on%s — reclaims never-claimed spaces older than %s, sweeping every %s", mode, s.reapAfter, interval)
	for {
		s.reapJob() // shares the /jobs/reap lock: never two sweeps at once
		time.Sleep(interval)
	}
}

// reapOnce reclaims never-claimed spaces older than reapAfter. It deletes only a
// space the control daemon confirms was NEVER set up (setup_complete absent), that
// nobody beyond the pre-seeded admin joined (members <= 1), AND that has zero
// content (no messages or threads) — three independent guards, so a space with any
// real use survives all of them. Anything set up / in use / with content / whose
// status can't be read is left untouched (a stats error is a skip, never a reap).
// A per-sweep cap (reapMax) bounds the blast radius of any future mis-classification
// to a handful of recoverable archives before an operator would notice. Returns counts.
func (s *cloudServer) reapOnce(now time.Time) (reaped, kept int) {
	// The pay-first drain (billing.go): unpaid allocations from the retired
	// checkout-create can never complete (Stripe sessions expire after 24h),
	// so sweep them out here now that no create path prunes on the way in.
	// A paid row is never pending, so money is never pruned. Dry-run deletes
	// nothing, this included.
	if !s.reapDryRun {
		if n, err := s.db.prunePendingCreates(now.Add(-48 * time.Hour).Unix()); err == nil && n > 0 {
			log.Printf("cloud: reaper: pruned %d expired pending create(s)", n)
		}
	}
	cutoff := now.Add(-s.reapAfter).Unix()
	cands, err := s.db.spacesOlderThan(cutoff)
	if err != nil {
		log.Printf("cloud: reaper: ledger query: %v", err)
		return 0, 0
	}
	var onCarloku map[string]bool
	if s.carlokuProv != nil && len(cands) > 0 {
		onCarloku = s.carlokuBundles() // one listing per sweep
	}
	for _, c := range cands {
		st, err := s.spaceStats(c.ID, c.Host)
		if err != nil {
			if onCarloku[carlokuLabel(c.Host)] {
				// A sleeping Carloku space's report goes stale: wake it so it
				// reports, and decide on a later sweep.
				log.Printf("cloud: reaper: skip %s (no fresh report) — waking it to report", c.Host)
				go s.wakeSpace(c.Host)
				continue
			}
			log.Printf("cloud: reaper: skip %s (stats unavailable): %v", c.Host, err)
			continue
		}
		if st.SetupComplete || st.Members > 1 || st.HasContent {
			kept++
			continue // set up, someone else joined, or has content — never reap
		}
		created := time.Unix(c.CreatedAt, 0).UTC().Format(time.RFC3339)
		if s.reapDryRun {
			log.Printf("cloud: reaper: WOULD reclaim %s (id %d, never set up, created %s)", c.Host, c.ID, created)
			continue
		}
		if s.reapMax > 0 && reaped >= s.reapMax {
			log.Printf("cloud: reaper: per-sweep cap (%d) reached — deferring the rest to the next sweep", s.reapMax)
			break
		}
		// Already gone (an operator removed it) still clears the row.
		if _, err := s.deleteSpace(c.Host, onCarloku); err != nil {
			log.Printf("cloud: reaper: delete %s failed: %v", c.Host, err)
			continue
		}
		if err := s.db.deleteSpaceByID(c.ID); err != nil {
			log.Printf("cloud: reaper: ledger delete %s (id %d): %v", c.Host, c.ID, err)
		}
		log.Printf("cloud: reaper: reclaimed never-claimed space %s (id %d, created %s)", c.Host, c.ID, created)
		reaped++
	}
	if reaped > 0 || kept > 0 {
		log.Printf("cloud: reaper: swept %d candidate(s) — %d reclaimed, %d still in use", len(cands), reaped, kept)
	}
	return reaped, kept
}

// ---- self-reclaim (the create path's escape hatch) ------------------------------

// reclaimAge is how old one of the account's own spaces must be before a
// quota-blocked create may reclaim it. Setup takes minutes, so an hour cleanly
// separates "abandoned yesterday, retrying now" (reclaim) from "setting it up
// in another tab right now" (never touch) — and the home page keeps the setup
// link for continuing inside the window.
const reclaimAge = time.Hour

// reclaimOwnSpace frees at most one quota slot for (caller, requester) by
// reclaiming their own oldest abandoned allocation: a pending row whose create
// died between allocate and finalize, or a provisioned space that clears the
// reaper's never-used guards (never set up, nobody joined, zero content) —
// plus ownership and the age gate on top. Data still archives to /data/trash
// via controld, same as the reaper. A stats error is a skip, never a reclaim.
// Returns whether a slot was freed.
func (s *cloudServer) reclaimOwnSpace(callerID, requester string) bool {
	cands, err := s.db.reclaimCandidates(callerID, requester, time.Now().Add(-reclaimAge).Unix())
	if err != nil {
		log.Printf("cloud: self-reclaim: ledger query: %v", err)
		return false
	}
	for _, c := range cands {
		if c.Host == "" {
			// A pending row this old is a dead create (real ones finalize in
			// seconds); there is no instance behind it — ledger-only cleanup.
			if err := s.db.deleteSpaceByID(c.ID); err != nil {
				log.Printf("cloud: self-reclaim: clear stale pending row (id %d): %v", c.ID, err)
				continue
			}
			log.Printf("cloud: self-reclaim: cleared stale pending allocation (id %d, requester of caller %.8s…)", c.ID, callerID)
			return true
		}
		st, err := s.spaceStats(c.ID, c.Host)
		if err != nil {
			log.Printf("cloud: self-reclaim: skip %s (stats unavailable): %v", c.Host, err)
			continue
		}
		if st.SetupComplete || st.Members > 1 || st.HasContent {
			continue // in real use — the quota refusal stands
		}
		if _, err := s.deleteSpace(c.Host, nil); err != nil {
			log.Printf("cloud: self-reclaim: delete %s failed: %v", c.Host, err)
			continue
		}
		if err := s.db.deleteSpaceByID(c.ID); err != nil {
			log.Printf("cloud: self-reclaim: ledger delete %s (id %d): %v", c.Host, c.ID, err)
		}
		log.Printf("cloud: self-reclaim: reclaimed %s (id %d) — owner's own never-set-up space, making room for their new create", c.Host, c.ID)
		return true
	}
	return false
}
