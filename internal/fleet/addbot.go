package fleet

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"lchat/internal/bot"
	"lchat/internal/cli"
	"lchat/internal/dnsname"
	"lchat/internal/envfile"
	"lchat/internal/envvar"
	"lchat/internal/registry"
)

// botEnvPath / botSessionDir: the per-instance sidecar convention — the
// EnvironmentFile add-bot writes (which lchat-bot@.service and the activator's
// co-spawn both exec against) and the session dir the sidecar persists its
// identities in. "Does this host have a sidecar?" is defined as botEnvPath
// existing — derived from the filesystem everywhere, the way the systemd units
// do it, never a registry column that could drift from what's staged.
func botEnvPath(host string) string    { return filepath.Join(instanceDataDir, host+"-bot.env") }
func botSessionDir(host string) string { return filepath.Join(instanceDataDir, host+"-bot") }

// botMintBase resolves the URL invites are minted against — a var so tests
// can point a fake host at an httptest instance.
var botMintBase = func(host string) string { return "https://" + host }

// mintAgentInvite is bot.MintAgentInvite behind a seam, so attachBot's tests
// can count mints without a live instance. The mint itself is tested against
// a real instance in internal/messenger (bot_test.go).
var mintAgentInvite = bot.MintAgentInvite

// attachBot stands a sidecar up for an instance: mint one agent invite per
// identity via the instance's admin API (pure Go since #856), write the
// sidecar's EnvironmentFile, hand ownership to the service user, and start
// lchat-bot@<host> — unless the host hibernates, where the activator co-spawns
// the sidecar instead (starting the always-on unit would double-run it; on an
// already-awake child the activator's sweep adopts the staged env within
// seconds). Idempotent by env-file existence: a host with a staged bot env is
// left exactly as it is. Shared by `lchat add-bot` and controld's attach-bot
// endpoint (#858 — the AI opt-in's provisioner).
func attachBot(host string, hibernating bool, identities []bot.IdentitySpec, apiKey, model, unitPrefix string) (string, error) {
	envPath := botEnvPath(host)
	if _, err := os.Stat(envPath); err == nil {
		return "already staged", nil
	}
	env, err := envfile.Read(filepath.Join(instanceDataDir, host+".env"))
	if err != nil {
		return "", fmt.Errorf("read instance env: %w", err)
	}
	admin := env["LCHAT_ADMIN_TOKEN"]
	if admin == "" {
		return "", fmt.Errorf("no LCHAT_ADMIN_TOKEN for %s", host)
	}

	base := botMintBase(host)
	sessionDir := botSessionDir(host)
	botEnv := map[string]string{"LCHAT_BASE": "https://" + host}
	if apiKey != "" {
		botEnv["ANTHROPIC_API_KEY"] = apiKey
	}
	if model != "" {
		botEnv["LCHAT_MODEL"] = model
	}
	for _, id := range identities {
		t, err := mintAgentInvite(base, admin, id.Label, id.Desc, model)
		if err != nil {
			return "", fmt.Errorf("mint %s invite: %w", id.Label, err)
		}
		botEnv[id.InviteVar] = t
		botEnv[id.SessionVar] = filepath.Join(sessionDir, id.SessionFile)
	}

	// Persistent per-instance session dir + the sidecar's EnvironmentFile (0600 —
	// it holds the invites and the API key).
	if err := os.MkdirAll(sessionDir, 0o750); err != nil {
		return "", fmt.Errorf("mkdir %s: %w", sessionDir, err)
	}
	if err := envfile.Write(envPath, botEnv); err != nil {
		return "", fmt.Errorf("write bot env: %w", err)
	}
	// Provisioning runs as root, so MkdirAll and envfile.Write leave these root-owned.
	// But the bot unit runs as serviceUser (hardened units) and must WRITE its
	// session files into sessionDir — otherwise the sidecar can't persist, and
	// the first boot crash-loops after burning its one-time invites. Hand both
	// to the service user.
	chownToService(sessionDir)
	chownToService(envPath)

	unit := unitPrefix + host
	if hibernating {
		return "staged (hibernating host: the activator co-spawns the sidecar)", nil
	}
	if err := systemctl("enable", "--now", unit); err != nil {
		return "", fmt.Errorf("start %s: %v (invites minted; env written to %s)", unit, err, envPath)
	}
	return "started " + unit, nil
}

// RunAddBot: `lchat add-bot <host>` — provision the sidecar (Claude + Eleven)
// for an instance, via attachBot above. The instance must be up first (Eleven
// baselines the roster on its first tick). See docs/instance-router.md.
func RunAddBot(args []string) {
	fs := flag.NewFlagSet("add-bot", flag.ExitOnError)
	registryPath := fs.String("registry", envvar.Or("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	model := fs.String("model", "", "LCHAT_MODEL for the bots (optional; sidecar default otherwise)")
	botUnit := fs.String("unit", envvar.Or("LCHAT_BOT_UNIT", "lchat-bot@"), "systemd bot unit template prefix")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))
	// The API key is a secret, so read it from the environment (a flag would leak it
	// into the process table + shell history).
	apiKey := strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY"))

	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !dnsname.Valid(host) {
		cli.Die("add-bot: invalid host %q", host)
	}

	// The instance must exist (the bot connects to it), and we need its admin token
	// (from the instance's EnvironmentFile) to mint agent invites.
	reg, err := registry.Open(*registryPath)
	if err != nil {
		cli.Die("add-bot: open registry: %v", err)
	}
	rt, err := reg.Get(host)
	if err != nil {
		cli.Die("add-bot: %v", err)
	}
	if rt == nil || rt.Kind != "instance" {
		cli.Die("add-bot: %q is not a messenger instance (run add-instance first)", host)
	}

	msg, err := attachBot(host, rt.Hibernate, []bot.IdentitySpec{bot.ElevenIdentity}, apiKey, *model, *botUnit)
	if err != nil {
		cli.Die("add-bot: %v", err)
	}
	unit := *botUnit + host
	fmt.Printf("added bot sidecar for %s — %s\n", host, msg)
	if apiKey == "" {
		fmt.Printf("  note: no ANTHROPIC_API_KEY in env — bots are deterministic-only (Eleven welcomes +\n"+
			"        slash commands); add ANTHROPIC_API_KEY to %s and restart %s for AI replies\n", botEnvPath(host), unit)
	}
	fmt.Printf("  logs: journalctl -u %s -f\n", unit)
}
