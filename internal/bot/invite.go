package bot

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"lchat/internal/e2ee"
)

// botIdentitySpec is one identity a sidecar hosts: which env vars carry its
// invite + session path, and the catalog metadata its agent invite is minted
// with. The stock identity is catalog-available so Eleven's roster baseline
// sees the joined members (docs/bots.md). Eleven is the only one now: the
// Announcer is retired (the server announces its own release notes,
// internal/messenger/announce.go), and so is Claude (Eleven answers general questions too).
type IdentitySpec struct {
	InviteVar, SessionVar, SessionFile, Label, Desc string
}

var ElevenIdentity = IdentitySpec{
	"LCHAT_ELEVEN_INVITE", "LCHAT_ELEVEN_SESSION", "eleven-session.json",
	"Eleven", "Your guide to the app — I welcome new members.",
}

// mintAgentInvite mints one agent invite via the instance's admin API and
// returns the bare invite secret T (the sidecar's LCHAT_*_INVITE). The secret
// never reaches the server — only the id + claim hash derived from it do,
// via the same HKDF walk (e2ee.DeriveInvite) the claiming sidecar runs, which
// is what keeps the two sides' crypto from diverging now that no shared
// crypto.js sits between them.
func MintAgentInvite(base, admin, label, desc, model string) (string, error) {
	raw := make([]byte, 16) // matches web/static/crypto.js randomSecret()
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	t := e2ee.B64uEncode(raw)
	inv, err := e2ee.DeriveInvite(t)
	if err != nil {
		return "", err
	}
	body, err := json.Marshal(map[string]any{
		"label":      label,
		"id":         inv.ID,
		"wrapped":    "", // fresh-identity invite: the sidecar generates its own keypair
		"claim_hash": inv.ClaimHash,
		"agent":      true,
		// In the Helpers catalog, so Eleven's roster baseline sees members.
		"available_to_members": true,
		"description":          desc,
		"model":                model,
		"listen":               "mention",
	})
	if err != nil {
		return "", err
	}
	req, err := http.NewRequest("POST", base+"/api/admin/key-invites", bytes.NewReader(body))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+admin)
	client := &http.Client{Timeout: 30 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		detail, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return "", fmt.Errorf("POST /api/admin/key-invites: HTTP %d %s", resp.StatusCode, strings.TrimSpace(string(detail)))
	}
	return t, nil
}
