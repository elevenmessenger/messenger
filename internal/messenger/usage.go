// usage.go — the instance half of the usage pipe (#857,
// docs/ai-provisioning.md phase 1). The sidecar counts model spend (it's the
// only place spend is visible) and reports here over its bot token; this
// handler validates and relays to the cloud ledger, authenticating with the
// per-space meter token the provisioner pushed into the env
// (LCHAT_METER_URL / LCHAT_METER_TOKEN). The instance persists nothing — it
// stays a stateless relay, and rows are quantities only (token counts,
// request counts, run counts), never content, per the
// meter-only-what-ciphertext-exposes rule (#668).
//
// Unconfigured — a self-hosted instance, or a BYO-key space — the handler
// accepts and drops: the sidecar keeps working and nothing is recorded
// anywhere. The relayed response carries the space's AI budget state back to
// the sidecar; today the cloud always answers "ok" (phase 3 computes it).

package messenger

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"path"
	"time"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
	"lchat/internal/httpjson"
	"lchat/internal/usage"
)

// postBotUsage ingests a sidecar's usage report. The right principal is a
// bot's own device token, same gate as the charter wake-time report.
func (s *Server) postBotUsage(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token    string      `json:"token"`
		ReportID string      `json:"report_id"`
		Rows     []usage.Row `json:"rows"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.db.deviceTokenUser(body.Token)
	if !ok || !s.db.isAgent(uid) {
		httpjson.Error(w, http.StatusForbidden, "bot token required")
		return
	}
	if err := usage.ValidateReport(body.ReportID, body.Rows); err != nil {
		httpjson.Error(w, http.StatusBadRequest, err.Error())
		return
	}
	if s.meterURL == "" || s.meterToken == "" {
		// No meter configured: accept and drop, and say so — "unmetered" is
		// what lets a BYO-key or self-hosted sidecar tell "nothing counts
		// here" from "the meter is down".
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "budget": map[string]any{"state": "unmetered"}})
		return
	}
	budget, err := relayUsage(s.meterURL, s.meterToken, body.ReportID, body.Rows)
	if err != nil {
		// The sidecar restores its counters and retries next tick — nothing
		// is lost to a cloud blip, so a plain 502 is the whole story.
		httpjson.Error(w, http.StatusBadGateway, "usage relay failed")
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "budget": budget})
}

// meterSibling swaps the last path segment of the meter URL for a sibling
// endpoint — the meter env carries one URL (…/api/usage) and the opt-in
// signal (…/api/ai-optin) rides the same credential and base.
func meterSibling(meterURL, name string) string {
	u, err := url.Parse(meterURL)
	if err != nil {
		return ""
	}
	u.Path = path.Join(path.Dir(u.Path), name)
	return u.String()
}

// signalAIOptIn tells the provisioner this space wants its bot sidecar
// (#858). Fire-and-forget from setSettings: the attach is idempotent, a
// failure only means the admin flips the toggle again (or asks), and a
// self-hosted instance (no meter env) has no provisioner to ask.
//
// 🤖 The space mints its own Eleven invite and hands it over on this call
// (docs/cloud-on-carloku.md § AI opt-in): on Carloku there is no controld
// holding the space's admin token, so the space, which owns its roster, makes
// the one-time agent invite itself. It's a fresh-identity invite (nothing
// wrapped): the claim secret lets one bot join and generate its own keypair,
// and unlocks no key. Cloud seals it into the bots app's settings straight
// away. If the provisioner didn't take it (a router-box space, where controld
// mints its own; a failure; an older cloud), the unclaimed bot member is
// removed again, so the roster never keeps a ghost Eleven.
func (s *Server) signalAIOptIn() {
	if s.meterURL == "" || s.meterToken == "" {
		return
	}
	target := meterSibling(s.meterURL, "ai-optin")
	if target == "" {
		return
	}
	invite, botUID, err := s.elevenInviteForOptIn()
	if err != nil {
		log.Printf("ai-optin: minting Eleven's invite: %v (asking without one)", err)
	}
	var body []byte
	if invite != "" {
		body, _ = json.Marshal(map[string]string{"eleven_invite": invite})
	}
	used := false
	defer func() {
		if botUID != "" && !used {
			if err := s.db.removeUser(botUID); err != nil {
				log.Printf("ai-optin: removing the unclaimed Eleven invite: %v", err)
			}
		}
	}()
	req, err := http.NewRequest("POST", target, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Authorization", "Bearer "+s.meterToken)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	client := &http.Client{Timeout: 60 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		log.Printf("ai-optin: provisioner unreachable: %v", err)
		return
	}
	defer resp.Body.Close()
	var out struct {
		InviteUsed bool   `json:"invite_used"`
		Detail     string `json:"detail"`
		Error      string `json:"error"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&out)
	if resp.StatusCode != http.StatusOK {
		log.Printf("ai-optin: provisioner answered HTTP %d %s", resp.StatusCode, out.Error)
		return
	}
	used = out.InviteUsed
	log.Printf("ai-optin: sidecar requested from the provisioner (%s)", out.Detail)
}

// elevenInviteForOptIn mints the one-time agent invite for this space's
// Eleven, unless it already has one that joined. A never-claimed Eleven left
// by an earlier attempt is removed first, so retries don't pile up bot
// members. Returns the invite secret and the new bot's user id ("" for both
// when no invite is needed, or bots are turned off for the space).
func (s *Server) elevenInviteForOptIn() (secret, uid string, err error) {
	joined, pending, err := s.db.agentsLabelled(bot.ElevenIdentity.Label)
	if err != nil || joined {
		return "", "", err
	}
	for _, id := range pending {
		if err := s.db.removeUser(id); err != nil {
			return "", "", err
		}
	}
	if !s.db.botsEnabled() {
		return "", "", nil
	}
	secret, err = e2ee.RandomSecret()
	if err != nil {
		return "", "", err
	}
	inv, err := e2ee.DeriveInvite(secret)
	if err != nil {
		return "", "", err
	}
	// The same rows POST /api/admin/key-invites writes for add-bot's mint
	// (mintAgentInvite): an agent user with Eleven's catalog entry, and its
	// fresh-identity invite.
	if uid, err = s.db.createUser(bot.ElevenIdentity.Label); err != nil {
		return "", "", err
	}
	if err = s.db.setUserAgent(uid); err == nil {
		err = s.db.setBotConfig(uid, "", "", "", "mention", bot.ElevenIdentity.Desc, true)
	}
	if err == nil {
		err = s.db.createKeyInvite(inv.ID, uid, "", inv.ClaimHash, 0)
	}
	if err != nil {
		_ = s.db.removeUser(uid)
		return "", "", err
	}
	return secret, uid, nil
}

// relayUsage forwards a validated report to the cloud ledger and returns the
// budget object from its response.
func relayUsage(meterURL, meterToken, reportID string, rows []usage.Row) (map[string]any, error) {
	raw, err := json.Marshal(map[string]any{"report_id": reportID, "rows": rows})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest("POST", meterURL, bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+meterToken)
	client := &http.Client{Timeout: 15 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("meter: HTTP %d", resp.StatusCode)
	}
	var out struct {
		OK     bool           `json:"ok"`
		Budget map[string]any `json:"budget"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, err
	}
	if out.Budget == nil {
		out.Budget = map[string]any{"state": "ok"}
	}
	return out.Budget, nil
}
