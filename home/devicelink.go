// Sign in a new device from one you already have — the whole-account
// counterpart of a per-space add-device link (docs/invite-redesign.md), for
// the member whose passkey no provider on the new machine can reach.
//
// A signed-in device generates a one-time secret T (128-bit, carried only in
// the link's #fragment), derives {id, wrapKey, claimSecret} from it (HKDF,
// domain-separated — home/web/static/homelink.js and HomeCrypto.swift are the
// byte-compatible clients), wraps {v, dek, credId} under wrapKey, and POSTs
// {id, wrapped, claim_hash} here. The new device derives the same values from
// the pasted link, proves knowledge of T by presenting claimSecret, and gets
// back the wrapped payload plus a fresh device link token of its own — so the
// devices list stays honest and revocation granularity survives.
//
// The server never sees T, the DEK, or anything it can open: `wrapped` is
// AES-GCM ciphertext under a key derived from T, and the claim gate means
// even a party that learns an id (logs, the mint body) can neither claim nor
// decrypt. Links live IN MEMORY only (the enrolstatus.go precedent): they're
// minutes-lived and single-use, a restart just means minting again — and the
// wrapped ciphertext never touches disk at all.
package main

import (
	"crypto/subtle"
	"encoding/json"
	"io"
	"net/http"
	"sync"
	"time"
)

const (
	deviceLinkTTL     = 15 * time.Minute
	deviceLinkCap     = 10000 // memory guard; links are low-volume
	deviceLinkPerUser = 10    // outstanding links per account
	maxWrappedBytes   = 4096  // the payload is a small sealed JSON, not a blob
)

type deviceLink struct {
	userID    string
	wrapped   string // opaque b64url ciphertext — never inspected here
	claimHash string // hashToken(claimSecret); claiming needs the preimage
	created   time.Time
}

type deviceLinks struct {
	mu   sync.Mutex
	byID map[string]*deviceLink
	now  func() time.Time // injectable clock for tests
}

func newDeviceLinks() *deviceLinks {
	return &deviceLinks{byID: map[string]*deviceLink{}, now: time.Now}
}

// purgeLocked drops expired links; callers hold mu.
func (d *deviceLinks) purgeLocked() {
	cutoff := d.now().Add(-deviceLinkTTL)
	for id, l := range d.byID {
		if l.created.Before(cutoff) {
			delete(d.byID, id)
		}
	}
}

// mint records a link. full=true when a cap refused it. Re-minting the same
// id is allowed only for its own user (an idempotent client retry); another
// user's id can't be clobbered — free insurance, since colliding a 256-bit
// HKDF id without knowing its T shouldn't be possible anyway.
func (d *deviceLinks) mint(userID, id, wrapped, claimHash string) (full bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.purgeLocked()
	if existing, ok := d.byID[id]; ok && existing.userID != userID {
		return true
	}
	if len(d.byID) >= deviceLinkCap {
		return true
	}
	mine := 0
	for _, l := range d.byID {
		if l.userID == userID {
			mine++
		}
	}
	if mine >= deviceLinkPerUser {
		return true
	}
	d.byID[id] = &deviceLink{userID: userID, wrapped: wrapped, claimHash: claimHash, created: d.now()}
	return false
}

// claim burns a link iff the presented claim secret hashes to what the minter
// stored. A wrong claim leaves the link intact (an id alone must not be able
// to deny the real device), and every failure looks identical to the caller.
func (d *deviceLinks) claim(id, claimSecret string) (userID, wrapped string, ok bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.purgeLocked()
	l, found := d.byID[id]
	if !found {
		return "", "", false
	}
	if subtle.ConstantTimeCompare([]byte(hashToken(claimSecret)), []byte(l.claimHash)) != 1 {
		return "", "", false
	}
	delete(d.byID, id)
	return l.userID, l.wrapped, true
}

// ---- handlers ----------------------------------------------------------------

// mintDeviceLinkHandler stores a wrapped payload for a link the caller just
// generated. Auth: device link token — the minter must already be signed in
// (it holds the DEK it's wrapping; the server couldn't check that, but a
// token-less caller has nothing to hand over anyway).
func (s *Server) mintDeviceLinkHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var req struct {
		ID        string `json:"id"`
		Wrapped   string `json:"wrapped"`
		ClaimHash string `json:"claim_hash"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 8<<10)).Decode(&req); err != nil ||
		!b64urlShape(req.ID, 16, 64) || !hexShape(req.ClaimHash, 64) ||
		req.Wrapped == "" || len(req.Wrapped) > maxWrappedBytes {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	if s.links.mint(uid, req.ID, req.Wrapped, req.ClaimHash) {
		http.Error(w, "too many outstanding links", http.StatusTooManyRequests)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	json.NewEncoder(w).Encode(map[string]any{"expires_in": int(deviceLinkTTL.Seconds())})
}

// claimDeviceLinkHandler is the new device's single round trip: prove T,
// receive the wrapped payload and a fresh device token. Unauthenticated by
// nature (the whole point is this device has nothing yet) — rate-limited, and
// every failure is the same 404 so nothing about outstanding links leaks.
func (s *Server) claimDeviceLinkHandler(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ID    string `json:"id"`
		Claim string `json:"claim"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 8<<10)).Decode(&req); err != nil || req.ID == "" || req.Claim == "" {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	uid, wrapped, ok := s.links.claim(req.ID, req.Claim)
	if !ok {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	token, err := s.store.createLinkToken(uid)
	if err != nil {
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"wrapped": wrapped, "token": token})
}

// ---- shape checks -------------------------------------------------------------

func b64urlShape(s string, min, max int) bool {
	if len(s) < min || len(s) > max {
		return false
	}
	for _, c := range s {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

func hexShape(s string, exact int) bool {
	if len(s) != exact {
		return false
	}
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}
