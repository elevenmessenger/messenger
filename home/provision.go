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
	writeJSON(w, http.StatusOK, map[string]any{"spaces": s.cloud != nil})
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

// createSpace forwards one provisioning request; the user id is the quota key
// (opaque to the provisioner — random, no email or name anywhere).
func (c *cloudProvisioner) createSpace(requester string) (int, map[string]any, error) {
	payload, _ := json.Marshal(map[string]string{"requester": requester})
	req, err := http.NewRequest("POST", c.url+"/api/instances", bytes.NewReader(payload))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Content-Type", "application/json")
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
