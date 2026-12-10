package fleet

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/envfile"
)

// botTestDoubles records what attachBot did through its seams.
type botTestDoubles struct {
	systemctl []string // each call's args, space-joined
	mints     []string // "<base> <label>" per minted invite
}

// swapForBotTests points attachBot's seams at test doubles: the invite mint
// records instead of calling an instance, chown is a no-op (no service user
// on a dev machine), and systemctl records instead of running.
func swapForBotTests(t *testing.T) *botTestDoubles {
	t.Helper()
	oldData, oldMint, oldChown, oldSysctl := instanceDataDir, mintAgentInvite, chownToService, systemctl
	t.Cleanup(func() {
		instanceDataDir, mintAgentInvite, chownToService, systemctl = oldData, oldMint, oldChown, oldSysctl
	})
	instanceDataDir = t.TempDir()
	d := &botTestDoubles{}
	mintAgentInvite = func(base, admin, label, desc, model string) (string, error) {
		if admin != "admintok" {
			return "", fmt.Errorf("admin token %q", admin)
		}
		d.mints = append(d.mints, base+" "+label)
		return "invite-" + label, nil
	}
	chownToService = func(string) {}
	systemctl = func(args ...string) error {
		d.systemctl = append(d.systemctl, strings.Join(args, " "))
		return nil
	}
	return d
}

// attachBot stages a sidecar: one invite minted per identity (Eleven-only
// for the provisioner path) against the host's own origin, env staged with
// the right session vars, the unit started — and a second attach is a pure
// no-op (idempotence is what lets the opt-in signal fire on every flip).
func TestAttachBotStagesElevenOnly(t *testing.T) {
	d := swapForBotTests(t)
	host := "space.11ch.at"
	if err := envfile.Write(filepath.Join(instanceDataDir, host+".env"), map[string]string{"LCHAT_ADMIN_TOKEN": "admintok"}); err != nil {
		t.Fatal(err)
	}

	msg, err := attachBot(host, false, []bot.IdentitySpec{bot.ElevenIdentity}, "sk-test", "", "lchat-bot@")
	if err != nil {
		t.Fatalf("attachBot: %v", err)
	}
	if !strings.Contains(msg, "started lchat-bot@"+host) {
		t.Fatalf("msg = %q", msg)
	}
	env, err := envfile.Read(botEnvPath(host))
	if err != nil {
		t.Fatal(err)
	}
	if env["LCHAT_ELEVEN_INVITE"] != "invite-Eleven" || env["LCHAT_ELEVEN_SESSION"] == "" {
		t.Fatalf("Eleven identity missing from env: %v", env)
	}
	if env["LCHAT_INVITE"] != "" || env["LCHAT_SESSION"] != "" {
		t.Fatalf("provisioner path must stage Eleven only, got %v", env)
	}
	if env["ANTHROPIC_API_KEY"] != "sk-test" || env["LCHAT_BASE"] != "https://"+host {
		t.Fatalf("env: %v", env)
	}
	if len(d.systemctl) != 1 || d.systemctl[0] != "enable --now lchat-bot@"+host {
		t.Fatalf("systemctl calls: %v", d.systemctl)
	}
	if len(d.mints) != 1 || d.mints[0] != "https://"+host+" Eleven" {
		t.Fatalf("mints = %v, want one Eleven invite against the host", d.mints)
	}

	// Idempotent: attach again → no new invite, no unit action, "already".
	msg, err = attachBot(host, false, []bot.IdentitySpec{bot.ElevenIdentity}, "sk-test", "", "lchat-bot@")
	if err != nil || msg != "already staged" {
		t.Fatalf("re-attach: %q %v", msg, err)
	}
	if len(d.systemctl) != 1 {
		t.Fatalf("re-attach touched systemd: %v", d.systemctl)
	}
	if len(d.mints) != 1 {
		t.Fatalf("re-attach minted again: %v", d.mints)
	}
}

// A hibernating host stages the env and leaves systemd alone — the activator
// co-spawns (at wake, or the sweep adopts an awake child within seconds).
func TestAttachBotHibernatingSkipsUnit(t *testing.T) {
	d := swapForBotTests(t)
	host := "sleepy.11ch.at"
	if err := envfile.Write(filepath.Join(instanceDataDir, host+".env"), map[string]string{"LCHAT_ADMIN_TOKEN": "admintok"}); err != nil {
		t.Fatal(err)
	}
	msg, err := attachBot(host, true, []bot.IdentitySpec{bot.ElevenIdentity}, "", "", "lchat-bot@")
	if err != nil {
		t.Fatalf("attachBot: %v", err)
	}
	if !strings.Contains(msg, "activator co-spawns") {
		t.Fatalf("msg = %q", msg)
	}
	if len(d.systemctl) != 0 {
		t.Fatalf("hibernating attach must not touch systemd: %v", d.systemctl)
	}
	if _, err := os.Stat(botEnvPath(host)); err != nil {
		t.Fatalf("bot env not staged: %v", err)
	}
}
