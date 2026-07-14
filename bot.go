package main

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"lchat/internal/e2ee"
)

// botEnvPath / botSessionDir: the per-instance sidecar convention — the
// EnvironmentFile add-bot writes (which lchat-bot@.service and the activator's
// co-spawn both exec against) and the session dir the sidecar persists its
// identities in. "Does this host have a sidecar?" is defined as botEnvPath
// existing — derived from the filesystem everywhere, the way the systemd units
// do it, never a registry column that could drift from what's staged.
func botEnvPath(host string) string    { return filepath.Join(instanceDataDir, host+"-bot.env") }
func botSessionDir(host string) string { return filepath.Join(instanceDataDir, host+"-bot") }

// runAddBot: `lchat add-bot <host>` — provision the sidecar (Claude + Eleven)
// for an instance. It mints an agent invite per identity via the instance's
// admin API (pure Go since #856: internal/e2ee derives the invite id/claim
// from the secret with the same HKDF walk the sidecar's Provision runs, so
// the crypto can't diverge), writes the sidecar's EnvironmentFile, and starts
// lchat-bot@<host>. The instance must be up first (Eleven baselines the
// roster on its first tick). See docs/instance-router.md.
func runAddBot(args []string) {
	fs := flag.NewFlagSet("add-bot", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	model := fs.String("model", "", "LCHAT_MODEL for the bots (optional; sidecar default otherwise)")
	botUnit := fs.String("unit", envOr("LCHAT_BOT_UNIT", "lchat-bot@"), "systemd bot unit template prefix")
	_ = fs.Parse(reorderFlagsFirst(fs, args))
	// The API key is a secret, so read it from the environment (a flag would leak it
	// into the process table + shell history).
	apiKey := strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY"))

	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !validHost(host) {
		die("add-bot: invalid host %q", host)
	}

	// The instance must exist (the bot connects to it), and we need its admin token
	// (from the instance's EnvironmentFile) to mint agent invites.
	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("add-bot: open registry: %v", err)
	}
	rt, err := reg.get(host)
	if err != nil {
		die("add-bot: %v", err)
	}
	if rt == nil || rt.Kind != "instance" {
		die("add-bot: %q is not a messenger instance (run add-instance first)", host)
	}
	env, err := readEnvFile(filepath.Join(instanceDataDir, host+".env"))
	if err != nil {
		die("add-bot: read instance env: %v", err)
	}
	admin := env["LCHAT_ADMIN_TOKEN"]
	if admin == "" {
		die("add-bot: no LCHAT_ADMIN_TOKEN for %s", host)
	}

	base := "https://" + host
	sessionDir := botSessionDir(host)

	// One agent invite per identity. Both are catalog-available so Eleven's
	// roster baseline sees the joined members (docs/bots.md). (The Announcer is
	// retired: release notes are announced by the server itself — announce.go —
	// and read in the Admin app's update stream.)
	identities := []struct{ envVar, label, desc string }{
		{"LCHAT_INVITE", "Claude", "General assistant — DM me or @mention me in a group."},
		{"LCHAT_ELEVEN_INVITE", "Eleven", "Your guide to the app — I welcome new members."},
	}
	botEnv := map[string]string{
		"LCHAT_BASE":           base,
		"LCHAT_SESSION":        filepath.Join(sessionDir, "session.json"),
		"LCHAT_ELEVEN_SESSION": filepath.Join(sessionDir, "eleven-session.json"),
	}
	if apiKey != "" {
		botEnv["ANTHROPIC_API_KEY"] = apiKey
	}
	if *model != "" {
		botEnv["LCHAT_MODEL"] = *model
	}
	for _, id := range identities {
		t, err := mintAgentInvite(base, admin, id.label, id.desc, *model)
		if err != nil {
			die("add-bot: mint %s invite: %v", id.label, err)
		}
		botEnv[id.envVar] = t
	}

	// Persistent per-instance session dir + the sidecar's EnvironmentFile (0600 —
	// it holds the invites and the API key).
	if err := os.MkdirAll(sessionDir, 0o750); err != nil {
		die("add-bot: mkdir %s: %v", sessionDir, err)
	}
	envPath := botEnvPath(host)
	if err := writeEnvFile(envPath, botEnv); err != nil {
		die("add-bot: write bot env: %v", err)
	}
	// add-bot runs as root, so MkdirAll/writeEnvFile leave these root-owned. But the
	// bot unit runs as serviceUser (hardened units) and must WRITE its session files
	// into sessionDir — otherwise the sidecar can't persist, and the first boot
	// crash-loops after burning its one-time invites. Hand both to the service user.
	chownToService(sessionDir)
	chownToService(envPath)

	unit := *botUnit + host
	if rt.Hibernate {
		// An activator-managed host co-spawns its sidecar with each wake
		// (activator.go) — starting the always-on unit here would double-run
		// it. Staging the env file is enough: the sidecar joins on the host's
		// next wake and provisions itself from the invites then.
		fmt.Printf("added bot sidecar for %s (hibernating host: the activator co-spawns it on the next wake — no %s unit)\n", host, unit)
	} else if err := systemctl("enable", "--now", unit); err != nil {
		die("add-bot: start %s: %v (invites minted; env written to %s)", unit, err, envPath)
	} else {
		fmt.Printf("added bot sidecar for %s (%s)\n", host, unit)
	}
	if apiKey == "" {
		fmt.Printf("  note: no ANTHROPIC_API_KEY in env — bots are deterministic-only (Eleven welcomes +\n"+
			"        slash commands); add ANTHROPIC_API_KEY to %s and restart %s for AI replies\n", envPath, unit)
	}
	fmt.Printf("  logs: journalctl -u %s -f\n", unit)
}

// mintAgentInvite mints one agent invite via the instance's admin API and
// returns the bare invite secret T (the sidecar's LCHAT_*_INVITE). The secret
// never reaches the server — only the id + claim hash derived from it do,
// via the same HKDF walk (e2ee.DeriveInvite) the claiming sidecar runs, which
// is what keeps the two sides' crypto from diverging now that no shared
// crypto.js sits between them.
func mintAgentInvite(base, admin, label, desc, model string) (string, error) {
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
