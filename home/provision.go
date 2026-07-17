package main

// Space provisioning: a signed-in user asks their home server for a new Eleven
// space, and home forwards the request to a cloud provisioner
// (cloud.elevenmessenger.com — see docs/cloud-provisioner.md) using its minted
// caller token. Home's role is deliberately thin: authenticate the user (device
// link token), forward their opaque user id as the quota key, and relay the
// result. The setup link comes back to the client, which claims it and then
// adds the space to its own encrypted backup — the blob stays content-blind.
//
// Privacy note (deliberate, documented trade-off): provisioning is the one
// place home learns a relationship between a user and an instance hostname —
// operational metadata held by the provisioner's ledger, never in the blob.
// A user who never provisions never appears there.

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// cloudProvisioner is home's client for one cloud provisioner. nil when the
// deployment doesn't offer provisioning — home stays strictly additive.
type cloudProvisioner struct {
	url    string // e.g. https://cloud.elevenmessenger.com
	token  string // caller token minted by the provisioner's admin
	client *http.Client
}

func newCloudProvisioner(url, token string) *cloudProvisioner {
	if url == "" || token == "" {
		return nil
	}
	return &cloudProvisioner{
		url:   strings.TrimRight(url, "/"),
		token: token,
		// Creation waits on a real instance start + health check downstream, so
		// the timeout is generous.
		client: &http.Client{Timeout: 45 * time.Second},
	}
}

// featuresHandler advertises which optional features this home server offers,
// so the page can hide UI it can't serve. Public: it reveals only a boolean,
// never a token or endpoint that would work without one.
func (s *Server) featuresHandler(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"spaces": s.cloud != nil,
		"demo":   s.demo != nil && s.cloud != nil,
	})
}

// challengeHandler: POST /api/spaces/challenge — mint a proof-of-work
// challenge for the signed-in account (pow.go). bits 0 = the gate is off and
// creation needs no proof; the client checks this instead of a feature flag.
func (s *Server) challengeHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if s.pow == nil {
		writeJSON(w, http.StatusOK, map[string]any{"bits": 0})
		return
	}
	challenge, err := s.pow.mint(uid)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "challenge_failed"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"bits": s.pow.bits, "challenge": challenge})
}

// createSpaceHandler: POST /api/spaces — provision a new space for the
// signed-in user. Auth is the device link token (creating a space is additive,
// not destructive, so no fresh ceremony is demanded); the provisioner's
// per-user quota and this endpoint's rate limit bound abuse.
func (s *Server) createSpaceHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if s.cloud == nil {
		writeJSON(w, http.StatusNotImplemented, map[string]any{
			"error": "unavailable", "message": "this home server does not offer space creation",
		})
		return
	}
	// Gated to existing members: you can only create a space once you already
	// have one. A backup blob exists only after enrolling ≥1 space, and enrolling
	// needs a space you were invited into — so this keeps creation invite-gated
	// (not open to the world) without the server ever reading the E2E-encrypted
	// list. The client hides the button too; this is the boundary behind it.
	if _, _, hasBlob, err := s.store.getBlob(uid); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{
			"error": "create_failed", "message": "could not check your account",
		})
		return
	} else if !hasBlob {
		writeJSON(w, http.StatusForbidden, map[string]any{
			"error":   "not_eligible",
			"message": "You need at least one Eleven space before you can create a new one.",
		})
		return
	}
	// The proof-of-work gate (pow.go): when enabled, creation carries a solved
	// challenge. Checked AFTER the cheap gates so an ineligible caller never
	// burns CPU for a refusal, and before the provisioner is ever dialed.
	if s.pow != nil {
		var req struct {
			Challenge string `json:"challenge"`
			Nonce     string `json:"nonce"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 8<<10)).Decode(&req); err != nil || req.Challenge == "" {
			writeJSON(w, http.StatusForbidden, map[string]any{
				"error": "pow_required", "message": "This home server asks for a little proof of work first — try again.",
			})
			return
		}
		if err := s.pow.verify(uid, req.Challenge, req.Nonce); err != nil {
			writeJSON(w, http.StatusForbidden, map[string]any{
				"error": "pow_failed", "message": "The proof of work didn't check out — try again.",
			})
			return
		}
	}
	status, body, err := s.cloud.createSpace(uid)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "create_failed", "message": "could not reach the space provisioner",
		})
		return
	}
	// Relay the provisioner's stable codes as-is (201 created, 409 quota,
	// 503 at-capacity with its member-facing message); anything unexpected is
	// flattened so a client never depends on an undocumented shape.
	switch status {
	case http.StatusCreated, http.StatusConflict, http.StatusServiceUnavailable:
		writeJSON(w, status, body)
	default:
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "create_failed", "message": "space creation failed",
		})
	}
}

// listSpacesHandler: GET /api/spaces — the hosts this user provisioned (from
// the provisioner's ledger). Link-token auth: it's a read, and the client uses
// it only to decide which rows may offer "Delete space".
func (s *Server) listSpacesHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if s.cloud == nil {
		writeJSON(w, http.StatusOK, map[string]any{"spaces": []any{}})
		return
	}
	status, body, err := s.cloud.do("GET", "/api/instances?requester="+url.QueryEscape(uid), nil)
	if err != nil || status != http.StatusOK {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "list_failed"})
		return
	}
	writeJSON(w, http.StatusOK, body)
}

// deleteSpaceHandler: DELETE /api/spaces/{host} — permanently deprovision a
// space this user created. DESTRUCTIVE, so it demands a FRESH passkey ceremony
// (X-Ceremony-Proof), never a link token — same rule as revoking devices or
// deleting the backup: a stolen link token must never be able to destroy a
// space. Ownership is enforced downstream by the provisioner's ledger.
func (s *Server) deleteSpaceHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.ceremonyUser(r)
	if !ok {
		http.Error(w, "fresh passkey ceremony required", http.StatusUnauthorized)
		return
	}
	if s.cloud == nil {
		writeJSON(w, http.StatusNotImplemented, map[string]any{
			"error": "unavailable", "message": "this home server does not offer space management",
		})
		return
	}
	host := r.PathValue("host")
	status, body, err := s.cloud.do("DELETE",
		"/api/instances/"+url.PathEscape(host)+"?requester="+url.QueryEscape(uid), nil)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "delete_failed", "message": "could not reach the space provisioner",
		})
		return
	}
	switch status {
	case http.StatusOK, http.StatusNotFound:
		writeJSON(w, status, body)
	default:
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "delete_failed", "message": "space deletion failed",
		})
	}
}

// checkoutSpaceHandler: POST /api/spaces/{host}/checkout {tier} — ask the
// provisioner for a Stripe Checkout link to upgrade a space this user created,
// at the chosen tier (validated downstream against the provisioner's price
// book). Link-token auth (paying is additive, not destructive — same bar as
// creating); ownership is enforced downstream by the provisioner's ledger. The
// success/cancel URLs land back on this page, so the checkout is a same-tab
// round trip.
func (s *Server) checkoutSpaceHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if s.cloud == nil {
		writeJSON(w, http.StatusNotImplemented, map[string]any{
			"error": "unavailable", "message": "this home server does not offer upgrades",
		})
		return
	}
	var req struct {
		Tier string `json:"tier"`
		Band string `json:"band"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&req); err != nil || req.Tier == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"error": "bad_request", "message": "tier required",
		})
		return
	}
	host := r.PathValue("host")
	// The honor band (docs/pricing-bands.md) rides through verbatim; the
	// provisioner's price book is the validator. Empty = base, downstream.
	payload, _ := json.Marshal(map[string]string{
		"requester":   uid,
		"tier":        req.Tier,
		"band":        req.Band,
		"success_url": s.origin + "/?upgraded=" + url.QueryEscape(host),
		"cancel_url":  s.origin + "/",
	})
	status, body, err := s.cloud.do("POST", "/api/instances/"+url.PathEscape(host)+"/checkout", payload)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "checkout_failed", "message": "could not reach the space provisioner",
		})
		return
	}
	// Relay the provisioner's stable codes (200 link, 400 bad tier, 404 not
	// yours, 409 already upgraded, 501 no billing); flatten anything else.
	switch status {
	case http.StatusOK, http.StatusBadRequest, http.StatusNotFound, http.StatusConflict, http.StatusNotImplemented:
		writeJSON(w, status, body)
	default:
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "checkout_failed", "message": "couldn't start the upgrade",
		})
	}
}

// portalSpaceHandler: POST /api/spaces/{host}/portal — a Billing Portal link
// for a space this user created and pays for. Link-token auth (reading and
// managing your own subscription is not destructive of the SPACE; the portal
// itself is Stripe-hosted and Stripe-authenticated beyond this handoff).
func (s *Server) portalSpaceHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if s.cloud == nil {
		writeJSON(w, http.StatusNotImplemented, map[string]any{
			"error": "unavailable", "message": "this home server does not offer upgrades",
		})
		return
	}
	host := r.PathValue("host")
	payload, _ := json.Marshal(map[string]string{
		"requester":  uid,
		"return_url": s.origin + "/",
	})
	status, body, err := s.cloud.do("POST", "/api/instances/"+url.PathEscape(host)+"/portal", payload)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "portal_failed", "message": "could not reach the space provisioner",
		})
		return
	}
	switch status {
	case http.StatusOK, http.StatusNotFound, http.StatusConflict, http.StatusNotImplemented:
		writeJSON(w, status, body)
	default:
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": "portal_failed", "message": "couldn't open the billing page",
		})
	}
}

// createSpace forwards one provisioning request; the user id is the quota key
// (opaque to the provisioner — random, no email or name anywhere).
func (c *cloudProvisioner) createSpace(requester string) (int, map[string]any, error) {
	payload, _ := json.Marshal(map[string]string{"requester": requester})
	return c.do("POST", "/api/instances", payload)
}

// do sends one request to the provisioner with the caller token, returning the
// status + decoded JSON body.
func (c *cloudProvisioner) do(method, path string, payload []byte) (int, map[string]any, error) {
	var rd io.Reader
	if payload != nil {
		rd = bytes.NewReader(payload)
	}
	req, err := http.NewRequest(method, c.url+path, rd)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	var body map[string]any
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&body); err != nil {
		body = map[string]any{}
	}
	return resp.StatusCode, body, nil
}
