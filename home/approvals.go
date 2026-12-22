// 🤖 Approve from a device you already use — rung 3 of the recovery ladder
// (docs/accounts-and-recovery.md § Approve from another device). A new
// browser signs in with an identity anchor and lands sealed; a browser that
// is already signed in AND unlocked approves it, handing over the vault DEK
// wrapped to a key only the new browser holds. This file is the relay: it
// carries opaque values between the two browsers of ONE account and never
// sees anything it could use — no DEK, no usable key, not even the new
// browser's name (that rides encrypted to the approver's key).
//
// The exchange is a short-authentication-string key agreement, commit first
// so the relay can't grind the code (the MANA-IV / "commit-then-reveal" SAS
// shape; see the doc's threat analysis):
//
//  1. new device N:  POST {commit = SHA-256("eleven-approve-commit-v1" ‖ pubN ‖ nonceN)}
//  2. approver A:    POST contribute {pubA, nonceA}   (only after seeing the commit)
//  3. new device N:  POST reveal {pubN, nonceN, label = ECIES(label → pubA)}
//     both screens:  code = 6 digits of SHA-256("eleven-approve-sas-v1" ‖ pubN ‖ nonceN ‖ pubA ‖ nonceA)
//  4. approver A:    POST approve {wrap = pubA ‖ iv ‖ AES-GCM(HKDF(ECDH(privA, pubN)), DEK)}
//  5. new device N:  POST claim → the wrap, once; the request is gone
//
// A relay that substitutes its own keys must commit to them before it learns
// the other side's nonce, so each forgery is a single 1-in-a-million guess
// the person sees fail on the two screens. The relay checks the commitment
// too (step 3), but only as hygiene — both clients verify everything that
// matters themselves.
//
// State is in memory only (the enrolstatus.go / #1054 device-link pattern):
// requests are short-lived and single-use, a restart simply means asking
// again, and the ciphertext never touches disk. If home ever runs
// replicated, move this map into the store.

package main

import (
	"bytes"
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"sort"
	"sync"
	"time"
)

const (
	approvalTTL        = 10 * time.Minute
	approvalPerAccount = 3     // requests one account may have in play (see inPlay)
	approvalCap        = 10000 // memory guard across all accounts
	approvalBodyMax    = 2 << 10
	approvalLabelMax   = 512 // base64url chars of the sealed label (a short device name)
	// 🤖 A new device asks after its request every 2 seconds. One not heard
	// from for this long was probably abandoned (a closed tab), so it stops
	// counting toward the cap. Longer than the once a minute a hidden tab's
	// timers are throttled to. It is NOT withdrawn: a phone browser is frozen
	// while its owner is in the app allowing it.
	approvalQuiet = 90 * time.Second
	// Polls (both browsers ask every few seconds) authenticate through a
	// short in-memory cache so an object-store backend doesn't pay two reads
	// per poll. Writes always authenticate against the store.
	approvalAuthCacheTTL = 30 * time.Second
)

// The approval states, in order. declined is terminal (either side said no).
const (
	stWaiting     = "waiting"     // committed; no approver yet
	stContributed = "contributed" // an approver added its key + nonce
	stRevealed    = "revealed"    // the new device opened its commitment
	stApproved    = "approved"    // the wrapped DEK is waiting to be claimed
	stDeclined    = "declined"
)

type approval struct {
	id, uid           string
	creator, approver string // link-token device ids (store.linkTokenID)
	commit            string
	pubA, nonceA      string
	pubN, nonceN      string
	label             string // ECIES-sealed to pubA — opaque here
	wrap              string
	state             string
	created, expires  time.Time
	seq               uint64    // 🤖 opening order: the inbox is newest first
	seen              time.Time // 🤖 when the new device last called
}

// 🤖 inPlay: whether the request counts toward the per-account cap. A declined
// or abandoned one must not stop the person asking again.
func (x *approval) inPlay(now time.Time) bool {
	return x.state != stDeclined && now.Sub(x.seen) < approvalQuiet
}

type approvalAuth struct {
	uid, dev string
	until    time.Time
}

type approvals struct {
	mu   sync.Mutex
	byID map[string]*approval
	seq  uint64                  // last opening number handed out
	auth map[string]approvalAuth // token hash → cached identity (polls only)
	now  func() time.Time        // injectable clock for tests
	// limiter throttles OPENING requests per account (keyed by uid, not IP:
	// behind the router every caller shares one address, and the ceremony
	// limiter's bucket is for sign-ins). A few asks, then one per two minutes.
	limiter *rateLimiter
}

func newApprovals() *approvals {
	return &approvals{byID: map[string]*approval{}, auth: map[string]approvalAuth{}, now: time.Now,
		limiter: newRateLimiter(5, 1.0/120)}
}

// liveFor counts uid's unexpired requests (the operator support lookup).
func (a *approvals) liveFor(uid string) int {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.purgeLocked()
	n := 0
	for _, r := range a.byID {
		if r.uid == uid {
			n++
		}
	}
	return n
}

// purgeLocked drops expired requests and stale auth cache rows; callers hold mu.
func (a *approvals) purgeLocked() {
	now := a.now()
	for id, r := range a.byID {
		if !now.Before(r.expires) {
			delete(a.byID, id)
		}
	}
	for k, v := range a.auth {
		if !now.Before(v.until) {
			delete(a.auth, k)
		}
	}
}

// approvalCaller authenticates a request by link token and returns the
// account and the calling device's id. cached=true lets a poll reuse a
// recent answer (bounded staleness: approvalAuthCacheTTL).
func (s *Server) approvalCaller(r *http.Request, cached bool) (uid, dev string, ok bool) {
	tok := bearerToken(r)
	if tok == "" {
		return "", "", false
	}
	h := hashToken(tok)
	a := s.approvals
	if cached {
		a.mu.Lock()
		c, hit := a.auth[h]
		fresh := hit && a.now().Before(c.until)
		a.mu.Unlock()
		if fresh {
			return c.uid, c.dev, true
		}
	}
	uid, ok = s.store.linkTokenUser(h)
	if !ok {
		return "", "", false
	}
	dev = s.store.linkTokenID(h)
	a.mu.Lock()
	if len(a.auth) < approvalCap {
		a.auth[h] = approvalAuth{uid: uid, dev: dev, until: a.now().Add(approvalAuthCacheTTL)}
	}
	a.mu.Unlock()
	return uid, dev, true
}

// ---- value checks ------------------------------------------------------------

func b64u(s string) ([]byte, bool) {
	b, err := base64.RawURLEncoding.DecodeString(s)
	return b, err == nil
}

func validRandom32(s string) bool {
	b, ok := b64u(s)
	return ok && len(b) == 32
}

// validP256 accepts an uncompressed P-256 point that is actually on the curve.
func validP256(s string) bool {
	b, ok := b64u(s)
	if !ok || len(b) != 65 {
		return false
	}
	_, err := ecdh.P256().NewPublicKey(b)
	return err == nil
}

func approvalCommit(pubN, nonceN []byte) []byte {
	h := sha256.New()
	h.Write([]byte("eleven-approve-commit-v1"))
	h.Write(pubN)
	h.Write(nonceN)
	return h.Sum(nil)
}

func decodeApprovalBody(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, approvalBodyMax)).Decode(v); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return false
	}
	return true
}

// lookup returns the live request id for uid, or nil — a request of another
// account reads exactly like a missing one. Callers hold mu.
func (a *approvals) lookupLocked(id, uid string) *approval {
	a.purgeLocked()
	r := a.byID[id]
	if r == nil || r.uid != uid {
		return nil
	}
	return r
}

func approvalNotFound(w http.ResponseWriter) {
	http.Error(w, "no such request", http.StatusNotFound)
}

// ---- handlers ------------------------------------------------------------------

// approvalCreate (POST /api/approvals, rate-limited per account): the new
// device opens a request with its commitment.
func (s *Server) approvalCreate(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, false)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Commit string `json:"commit"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	if !validRandom32(body.Commit) {
		http.Error(w, "bad commit", http.StatusBadRequest)
		return
	}
	if !s.approvals.limiter.allow(uid) {
		http.Error(w, "too many requests — wait a minute", http.StatusTooManyRequests)
		return
	}
	id, err := randToken()
	if err != nil {
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	a.purgeLocked()
	if len(a.byID) >= approvalCap {
		http.Error(w, "busy — try again shortly", http.StatusServiceUnavailable)
		return
	}
	now := a.now()
	live := 0
	for _, x := range a.byID {
		if x.uid != uid {
			continue
		}
		if x.creator == dev {
			// 🤖 Asking again replaces this device's earlier request. Only its
			// newest page holds the keys for one, so an approver who picked an
			// older one would wait for a code that never comes.
			delete(a.byID, x.id)
			continue
		}
		if x.inPlay(now) {
			live++
		}
	}
	if live >= approvalPerAccount {
		http.Error(w, "too many open requests", http.StatusTooManyRequests)
		return
	}
	a.seq++
	req := &approval{id: id, uid: uid, creator: dev, commit: body.Commit, state: stWaiting,
		created: now, expires: now.Add(approvalTTL), seq: a.seq, seen: now}
	a.byID[id] = req
	writeJSON(w, http.StatusCreated, map[string]any{"id": id, "expires": req.expires.Unix()})
	// 🤖 Ping the account's OTHER devices (approvalpush.go) — never the one
	// asking. Off the request path; the 15-second poll stays the fallback.
	s.notifyApproval(uid, hashToken(bearerToken(r)))
}

// approvalList (GET /api/approvals): the approver's inbox — this account's
// requests from OTHER devices that are still waiting, or that this device is
// in the middle of approving. 🤖 Newest first: the request the person just made
// is the one they are looking at.
func (s *Server) approvalList(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, true)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	a := s.approvals
	a.mu.Lock()
	a.purgeLocked()
	open := []*approval{}
	for _, x := range a.byID {
		if x.uid != uid || x.creator == dev {
			continue
		}
		if x.state == stWaiting || (x.approver == dev && (x.state == stContributed || x.state == stRevealed)) {
			open = append(open, x)
		}
	}
	sort.Slice(open, func(i, j int) bool { return open[i].seq > open[j].seq })
	out := []map[string]any{}
	for _, x := range open {
		out = append(out, map[string]any{
			"id": x.id, "state": x.state, "commit": x.commit, "mine": x.approver == dev,
			"created": x.created.Unix(), "expires": x.expires.Unix(),
		})
	}
	a.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"approvals": out})
}

// approvalGet (GET /api/approvals/{id}): each side sees exactly what it needs
// next — the new device the approver's key + nonce, the approver the
// revealed commitment opening + sealed label. Everyone else in the account
// sees only the state.
func (s *Server) approvalGet(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, true)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	x := a.lookupLocked(r.PathValue("id"), uid)
	if x == nil {
		approvalNotFound(w)
		return
	}
	view := map[string]any{"id": x.id, "state": x.state, "expires": x.expires.Unix()}
	switch dev {
	case x.creator:
		x.seen = a.now()
		if x.pubA != "" {
			view["pub_a"], view["nonce_a"] = x.pubA, x.nonceA
		}
	case x.approver:
		view["commit"] = x.commit
		if x.pubN != "" {
			view["pub_n"], view["nonce_n"], view["label"] = x.pubN, x.nonceN, x.label
		}
	}
	writeJSON(w, http.StatusOK, view)
}

// approvalContribute (POST /api/approvals/{id}/contribute): an approver joins
// a waiting request with its key + nonce. First one wins; the new device
// itself can't approve its own request.
func (s *Server) approvalContribute(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, false)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Pub   string `json:"pub"`
		Nonce string `json:"nonce"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	if !validP256(body.Pub) || !validRandom32(body.Nonce) {
		http.Error(w, "bad key or nonce", http.StatusBadRequest)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	x := a.lookupLocked(r.PathValue("id"), uid)
	if x == nil {
		approvalNotFound(w)
		return
	}
	if dev == x.creator {
		http.Error(w, "a device can't approve itself", http.StatusConflict)
		return
	}
	if x.state != stWaiting {
		http.Error(w, "already being approved", http.StatusConflict)
		return
	}
	x.approver, x.pubA, x.nonceA, x.state = dev, body.Pub, body.Nonce, stContributed
	writeJSON(w, http.StatusOK, map[string]any{"state": x.state, "commit": x.commit})
}

// approvalReveal (POST /api/approvals/{id}/reveal): the new device opens its
// commitment (checked here as hygiene; the approver checks it for real) and
// sends its name sealed to the approver's key.
func (s *Server) approvalReveal(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, false)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Pub   string `json:"pub"`
		Nonce string `json:"nonce"`
		Label string `json:"label"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	pub, _ := b64u(body.Pub)
	nonce, _ := b64u(body.Nonce)
	label, labelOK := b64u(body.Label)
	if !validP256(body.Pub) || !validRandom32(body.Nonce) ||
		!labelOK || len(body.Label) > approvalLabelMax || len(label) < 65+12+16 {
		http.Error(w, "bad reveal", http.StatusBadRequest)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	x := a.lookupLocked(r.PathValue("id"), uid)
	if x == nil || dev != x.creator {
		approvalNotFound(w)
		return
	}
	if x.state != stContributed {
		http.Error(w, "not ready to reveal", http.StatusConflict)
		return
	}
	want, _ := b64u(x.commit)
	if !bytes.Equal(approvalCommit(pub, nonce), want) {
		http.Error(w, "reveal doesn't match the commitment", http.StatusBadRequest)
		return
	}
	x.pubN, x.nonceN, x.label, x.state = body.Pub, body.Nonce, body.Label, stRevealed
	x.seen = a.now()
	writeJSON(w, http.StatusOK, map[string]any{"state": x.state})
}

// approvalApprove (POST /api/approvals/{id}/approve): the approver — only the
// device that contributed — hands over the DEK wrapped to the new device.
// The wrap must be made FROM the approver's committed key (its first 65 bytes
// are pubA): that's what the new device checks, and it's cheap to hold here.
func (s *Server) approvalApprove(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, false)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Wrap string `json:"wrap"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	wrap, ok := b64u(body.Wrap)
	if !ok || len(wrap) != 65+12+32+16 {
		http.Error(w, "bad wrap", http.StatusBadRequest)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	x := a.lookupLocked(r.PathValue("id"), uid)
	if x == nil || dev != x.approver {
		approvalNotFound(w)
		return
	}
	if x.state != stRevealed {
		http.Error(w, "not ready to approve", http.StatusConflict)
		return
	}
	if pubA, _ := b64u(x.pubA); !bytes.Equal(wrap[:65], pubA) {
		http.Error(w, "wrap isn't from the approving key", http.StatusBadRequest)
		return
	}
	x.wrap, x.state = body.Wrap, stApproved
	writeJSON(w, http.StatusOK, map[string]any{"state": x.state})
}

// approvalClaim (POST /api/approvals/{id}/claim): the new device collects the
// wrap exactly once — the request is deleted in the same step.
func (s *Server) approvalClaim(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, false)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	x := a.lookupLocked(r.PathValue("id"), uid)
	if x == nil || dev != x.creator {
		approvalNotFound(w)
		return
	}
	if x.state != stApproved {
		http.Error(w, "not approved", http.StatusConflict)
		return
	}
	delete(a.byID, x.id)
	writeJSON(w, http.StatusOK, map[string]any{"wrap": x.wrap})
}

// approvalCancel (DELETE /api/approvals/{id}): the new device withdraws its
// request (gone at once), or any other device of the account says "not me" /
// "don't approve" (declined, so the new device can say so). A declined or
// approved request can't be re-opened.
func (s *Server) approvalCancel(w http.ResponseWriter, r *http.Request) {
	uid, dev, ok := s.approvalCaller(r, false)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	a := s.approvals
	a.mu.Lock()
	defer a.mu.Unlock()
	x := a.lookupLocked(r.PathValue("id"), uid)
	if x == nil {
		approvalNotFound(w)
		return
	}
	switch {
	case dev == x.creator:
		delete(a.byID, x.id)
	case x.state == stApproved:
		http.Error(w, "already approved", http.StatusConflict)
		return
	case x.approver != "" && dev != x.approver:
		// Mid-approval on another device — only that device (or the new one)
		// decides now.
		http.Error(w, "being approved on another device", http.StatusConflict)
		return
	default:
		x.state, x.wrap = stDeclined, ""
	}
	w.WriteHeader(http.StatusNoContent)
}
