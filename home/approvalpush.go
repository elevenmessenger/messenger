// 🤖 Approval pushes — "A device wants to open your spaces" on the devices you already use
// (docs/accounts-and-recovery.md § Approval pushes). When a new device opens
// an approval request (approvals.go), home pings the account's OTHER
// registered devices so the person doesn't have to have Eleven open on one:
//
//   - the iPhone app through the central APNs relay (push.elevenmessenger.com,
//     docs/push-relay.md) — home authenticates with its own relay bearer
//     token, exactly like an instance, and asks for the relay's FIXED
//     approval banner (the relay owns the words; home sends none);
//   - browsers through Web Push, signed with home's own VAPID key pair (env).
//
// The push is generic on purpose: no device name, no code, no account detail
// — the APNs banner's words live in internal/apns, the browser's in the
// service worker (home-sw.js), and neither reads anything from the push. A
// tap opens the approval view, where the request and its code are fetched
// over the authenticated relay as before. The 15-second poll stays as the
// fallback for everything that can't be pushed to.
//
// What home newly stores (metadata, never content — the deliberate trade
// Paul accepted 2026-10-03): for each registered device, its APNs device
// token or Web Push endpoint (+ the endpoint's two public encryption
// parameters), filed under the link token that registered it — so home knows
// which push addresses belong to which account. A registration dies with its
// link token (sign-out, a device removal's revocation) and expires if not
// refreshed within pushRegTTL.

package main

import (
	"bytes"
	"encoding/json"
	"log"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	webpush "github.com/SherClockHolmes/webpush-go"

	"lchat/internal/apns"
)

// pushRegTTL: a registration home hasn't heard from in this long is dropped.
// Devices re-register every unlocked launch/visit (at most daily), so only a
// device that stopped being used ages out.
const pushRegTTL = 60 * 24 * time.Hour

// pushReg is one device's push address, stored under its link token.
type pushReg struct {
	TokenHash   string `json:"-"`    // which link token registered it (store key)
	Kind        string `json:"kind"` // "apns" | "web"
	DeviceToken string `json:"device_token,omitempty"`
	Sandbox     bool   `json:"sandbox,omitempty"`
	Endpoint    string `json:"endpoint,omitempty"`
	P256dh      string `json:"p256dh,omitempty"`
	Auth        string `json:"auth,omitempty"`
	Updated     int64  `json:"updated"`
}

// approvalPush is the configured transports; nil fields = that transport off.
type approvalPush struct {
	relayURL, relayToken string // APNs through the central relay
	vapidPub, vapidPriv  string // Web Push
	vapidSubject         string
	// limiter bounds pushes per ACCOUNT (a phished sign-in can open requests;
	// it mustn't turn into a stream of buzzes on the person's phone).
	limiter *rateLimiter
	http    *http.Client
	// allowHost gates Web Push endpoints (tests widen it to httptest).
	allowHost func(host string) bool
	// wg lets tests wait for a fan-out to finish.
	wg sync.WaitGroup
}

func newApprovalPush(relayURL, relayToken, vapidPub, vapidPriv, vapidSubject string) *approvalPush {
	if vapidSubject == "" {
		vapidSubject = "admin@elevenmessenger.com"
	}
	return &approvalPush{
		relayURL:     strings.TrimRight(relayURL, "/"),
		relayToken:   relayToken,
		vapidPub:     vapidPub,
		vapidPriv:    vapidPriv,
		vapidSubject: strings.TrimPrefix(vapidSubject, "mailto:"), // webpush-go adds it
		limiter:      newRateLimiter(3, 1.0/120),
		// No redirects: push services (and the relay) answer directly, and a
		// followed redirect would step around the endpoint allowlist.
		http: &http.Client{Timeout: 15 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}},
		allowHost: knownPushHost,
	}
}

func (p *approvalPush) apnsOn() bool { return p != nil && p.relayURL != "" && p.relayToken != "" }
func (p *approvalPush) webOn() bool  { return p != nil && p.vapidPub != "" && p.vapidPriv != "" }

// knownPushHost allowlists the browsers' push services. A Web Push endpoint
// is a URL the CLIENT hands us and we later POST to — without this, a signed-
// in account could point home at anything (SSRF). Every real browser uses one
// of these.
func knownPushHost(host string) bool {
	host = strings.ToLower(host)
	switch host {
	case "fcm.googleapis.com", "android.googleapis.com", // Chrome, Edge-on-Android, Opera…
		"updates.push.services.mozilla.com", // Firefox
		"web.push.apple.com":                // Safari
		return true
	}
	return strings.HasSuffix(host, ".notify.windows.com") || // Edge on Windows
		strings.HasSuffix(host, ".push.apple.com")
}

func (p *approvalPush) validEndpoint(endpoint string) bool {
	if len(endpoint) > 2048 {
		return false
	}
	u, err := url.Parse(endpoint)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil {
		return false
	}
	return p.allowHost(u.Hostname())
}

// ---- handlers ------------------------------------------------------------------

// pushConfigHandler (GET /api/push/config, public): whether this home sends
// approval pushes, and the VAPID public key a browser subscribes with.
// Reveals only that the feature is on and a public key.
func (s *Server) pushConfigHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-cache")
	writeJSON(w, http.StatusOK, map[string]any{
		"web_key": s.push.vapidPubIfOn(),
		"apns":    s.push.apnsOn(),
	})
}

func (p *approvalPush) vapidPubIfOn() string {
	if p.webOn() {
		return p.vapidPub
	}
	return ""
}

// pushRegister (POST /api/push/register, link token): this device wants
// approval pushes. One registration per link token (a re-register replaces
// it and refreshes its expiry).
func (s *Server) pushRegister(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Kind        string `json:"kind"`
		DeviceToken string `json:"device_token"`
		Sandbox     bool   `json:"sandbox"`
		Endpoint    string `json:"endpoint"`
		P256dh      string `json:"p256dh"`
		Auth        string `json:"auth"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	reg := pushReg{Kind: body.Kind, Updated: time.Now().Unix()}
	switch body.Kind {
	case "apns":
		if !s.push.apnsOn() {
			http.Error(w, "push not offered", http.StatusNotFound)
			return
		}
		if !apns.ValidDeviceToken(body.DeviceToken) {
			http.Error(w, "bad device token", http.StatusBadRequest)
			return
		}
		reg.DeviceToken, reg.Sandbox = strings.ToLower(body.DeviceToken), body.Sandbox
	case "web":
		if !s.push.webOn() {
			http.Error(w, "push not offered", http.StatusNotFound)
			return
		}
		p256, okP := b64u(body.P256dh)
		auth, okA := b64u(body.Auth)
		if !s.push.validEndpoint(body.Endpoint) || !okP || len(p256) != 65 || !okA || len(auth) != 16 {
			http.Error(w, "bad subscription", http.StatusBadRequest)
			return
		}
		reg.Endpoint, reg.P256dh, reg.Auth = body.Endpoint, body.P256dh, body.Auth
	default:
		http.Error(w, "bad kind", http.StatusBadRequest)
		return
	}
	if err := s.store.putPushReg(uid, hashToken(bearerToken(r)), reg); err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// pushUnregister (POST /api/push/unregister, link token): this device stops
// getting approval pushes (Turn off, sign-out).
func (s *Server) pushUnregister(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if err := s.store.deletePushReg(uid, hashToken(bearerToken(r))); err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// ---- the fan-out -------------------------------------------------------------------

// notifyApproval pings every registered device of the account EXCEPT the one
// asking (requesterHash — its own link token). Best effort, off the request
// path, rate-limited per account; dead registrations are pruned.
func (s *Server) notifyApproval(uid, requesterHash string) {
	p := s.push
	if !p.apnsOn() && !p.webOn() {
		return
	}
	if !p.limiter.allow(uid) {
		return
	}
	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		regs, err := s.store.listPushRegs(uid)
		if err != nil {
			log.Printf("approval push: list: %v", err)
			return
		}
		cutoff := time.Now().Add(-pushRegTTL).Unix()
		for _, reg := range regs {
			if reg.TokenHash == requesterHash {
				continue // never buzz the device that's asking
			}
			if reg.Updated < cutoff {
				_ = s.store.deletePushReg(uid, reg.TokenHash)
				continue
			}
			if gone := p.send(reg); gone {
				_ = s.store.deletePushReg(uid, reg.TokenHash)
			}
		}
	}()
}

// send delivers one approval ping; true means the address is dead (prune it).
func (p *approvalPush) send(reg pushReg) (gone bool) {
	switch reg.Kind {
	case "apns":
		if !p.apnsOn() {
			return false
		}
		return p.sendAPNs(reg)
	case "web":
		if !p.webOn() || !p.validEndpoint(reg.Endpoint) {
			return false
		}
		return p.sendWeb(reg)
	}
	return false
}

// sendAPNs asks the relay for its fixed approval banner. Content-blind
// logging: outcome only — never the device token.
func (p *approvalPush) sendAPNs(reg pushReg) bool {
	body, _ := json.Marshal(map[string]any{"device_token": reg.DeviceToken, "sandbox": reg.Sandbox, "approval": true})
	req, err := http.NewRequest("POST", p.relayURL+"/api/push", bytes.NewReader(body))
	if err != nil {
		return false
	}
	req.Header.Set("Authorization", "Bearer "+p.relayToken)
	req.Header.Set("Content-Type", "application/json")
	resp, err := p.http.Do(req)
	if err != nil {
		log.Printf("approval push[apns]: relay unreachable")
		return false
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusGone {
		return true
	}
	if resp.StatusCode/100 != 2 {
		log.Printf("approval push[apns]: relay status %d", resp.StatusCode)
	}
	return false
}

// sendWeb sends a generic Web Push (the service worker shows fixed words and
// ignores the payload). 404/410 = the subscription is gone.
func (p *approvalPush) sendWeb(reg pushReg) bool {
	resp, err := webpush.SendNotification([]byte(`{"kind":"approval"}`), &webpush.Subscription{
		Endpoint: reg.Endpoint,
		Keys:     webpush.Keys{P256dh: reg.P256dh, Auth: reg.Auth},
	}, &webpush.Options{
		HTTPClient:      p.http,
		Subscriber:      p.vapidSubject,
		VAPIDPublicKey:  p.vapidPub,
		VAPIDPrivateKey: p.vapidPriv,
		TTL:             int(approvalTTL / time.Second), // useless once the request expires
		Urgency:         webpush.UrgencyHigh,
	})
	if err != nil {
		log.Printf("approval push[web]: send error")
		return false
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusGone {
		return true
	}
	if resp.StatusCode/100 != 2 {
		log.Printf("approval push[web]: status %d", resp.StatusCode)
	}
	return false
}
