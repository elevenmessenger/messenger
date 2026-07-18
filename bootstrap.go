package main

import (
	_ "embed"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
)

// The systemd units ship inside the binary (source of truth: deploy/systemd), so
// `lchat bootstrap` can provision a fresh box with no separate files to copy.
//
//go:embed deploy/systemd/lchat-router.service
var unitRouter string

//go:embed deploy/systemd/lchat@.service
var unitInstance string

//go:embed deploy/systemd/lchat-bot@.service
var unitBot string

// The webhook-ingest sidecar (incoming webhooks, docs/webhooks.md). Installs
// everywhere like the bot template; a host only runs one after `add-hooks`
// stages its /data/<host>-hooks.env and enables the unit.
//
//go:embed deploy/systemd/lchat-hooks@.service
var unitHooks string

// The push relay + home server are optional sibling services (one each per box).
// Their units install alongside the rest but stay inert until enabled with a
// /data/{push,home}.env present, so a box that runs neither is unaffected.
//
//go:embed deploy/systemd/lchat-push.service
var unitPush string

//go:embed deploy/systemd/lchat-home.service
var unitHome string

// The connect broker (OAuth relay, docs/integrations.md) is the third sibling
// service; like push/home it installs everywhere and stays inert until an
// operator stages /data/connect.env and enables it. This unit was hand-made on
// the box before it lived here — keep the two in step.
//
//go:embed deploy/systemd/lchat-connect.service
var unitConnect string

// The links redirector (11ch.at short links, issue #905) is also a sibling
// service, but unlike push/home it's a subcommand of this same binary, not a
// separate one, and holds no secrets or database — so it installs everywhere
// and is safe to enable immediately, no operator env-file step first.
//
//go:embed deploy/systemd/lchat-links.service
var unitLinks string

// The control daemon + cloud provisioner (self-serve space creation — see
// docs/cloud-provisioner.md). Like push/home they install everywhere but stay
// inert: controld needs an operator enable (its token file is minted below);
// cloud additionally needs /data/cloud.env.
//
//go:embed deploy/systemd/lchat-control.service
var unitControl string

//go:embed deploy/systemd/lchat-cloud.service
var unitCloud string

// The trial-tunnel gateway (`lchat try` — see docs/tunnel-try.md). Installs
// everywhere, stays inert until enabled; it only matters on a box that fronts
// a wildcard domain.
//
//go:embed deploy/systemd/lchat-tunnel.service
var unitTunnel string

// The auto-updater (updater.go): a root oneshot fired hourly by its timer.
// Enabled by bootstrap — a pass with no reachable release feed is a no-op, so
// it's safe everywhere, and a box provisioned tomorrow auto-updates without a
// runbook step anyone has to remember.
//
//go:embed deploy/systemd/lchat-update.service
var unitUpdate string

//go:embed deploy/systemd/lchat-update.timer
var unitUpdateTimer string

// serviceUser is the unprivileged account every unit runs as (see the hardened
// units in deploy/systemd). bootstrap creates it and hands it the data + runtime
// dirs; the router keeps CAP_NET_BIND_SERVICE to still bind :80/:443.
const serviceUser = "lchat"

// tmpfilesConf keeps /run/lchat across reboots (/run is tmpfs); bootstrap also
// creates it now. Owned by the service user so the non-root units can bind their
// sockets there.
const tmpfilesConf = "d /run/lchat 0750 " + serviceUser + " " + serviceUser + " -\n"

// ensureServiceUser creates the locked, home-less system user the units run as,
// idempotently.
func ensureServiceUser() {
	if _, err := user.Lookup(serviceUser); err == nil {
		return
	}
	out, err := exec.Command("useradd", "--system", "--user-group",
		"--no-create-home", "--shell", "/usr/sbin/nologin", serviceUser).CombinedOutput()
	if err != nil {
		die("bootstrap: create user %s: %v: %s", serviceUser, err, strings.TrimSpace(string(out)))
	}
}

// chownToService recursively gives a path to the service user (best-effort exec of
// chown -R, so it also fixes ownership of any data already present).
var chownToService = func(path string) {
	out, err := exec.Command("chown", "-R", serviceUser+":"+serviceUser, path).CombinedOutput()
	if err != nil {
		die("bootstrap: chown %s: %v: %s", path, err, strings.TrimSpace(string(out)))
	}
}

// ensureControlToken mints the control daemon's bearer token into a ROOT-only
// file, idempotently. Root-only is the point: every service shares the lchat
// uid, so this token — not socket permissions — is what separates "may create
// instances" (the cloud unit, via LoadCredential) from everything else.
func ensureControlToken() error {
	if _, err := os.Stat(controlTokenPath); err == nil {
		return nil
	}
	tok, err := randToken()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(controlTokenPath), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(controlTokenPath, []byte(tok+"\n"), 0o600); err != nil {
		return err
	}
	fmt.Printf("  minted %s (root-only)\n", controlTokenPath)
	return nil
}

// runBootstrap installs the systemd units + runtime dir and starts the router, so
// provisioning a fresh box is one command after the binary is copied to
// /opt/lchat/lchat. Idempotent — safe to re-run. See docs/instance-router.md.
func runBootstrap(args []string) {
	fs := flag.NewFlagSet("bootstrap", flag.ExitOnError)
	dataDir := fs.String("data-dir", "/data", "dir for per-instance DBs, env files, the registry, and the acme cache")
	unitDir := fs.String("unit-dir", "/etc/systemd/system", "systemd unit directory")
	noStart := fs.Bool("no-start", false, "install units but don't enable/start the router")
	_ = fs.Parse(args)

	ensureServiceUser()
	for _, d := range []string{*dataDir, filepath.Join(*dataDir, "acme"), "/run/lchat"} {
		if err := os.MkdirAll(d, 0o750); err != nil {
			die("bootstrap: mkdir %s: %v", d, err)
		}
	}
	// The version store + per-instance live symlinks (see versions.go). World-
	// readable/executable so the sandboxed instance units can exec their binary;
	// only root (the operator running deploy/stage) writes here.
	for _, d := range []string{versionsDir(), liveDir()} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			die("bootstrap: mkdir %s: %v", d, err)
		}
	}
	if err := os.Chmod("/run/lchat", 0o750); err != nil {
		die("bootstrap: chmod /run/lchat: %v", err)
	}
	// The units run as serviceUser, so it must own where they read/write.
	chownToService(*dataDir)
	chownToService("/run/lchat")

	write := func(path, content string) {
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			die("bootstrap: write %s: %v", path, err)
		}
		fmt.Printf("  wrote %s\n", path)
	}
	write(filepath.Join(*unitDir, "lchat-router.service"), unitRouter)
	write(filepath.Join(*unitDir, "lchat@.service"), unitInstance)
	write(filepath.Join(*unitDir, "lchat-bot@.service"), unitBot)
	write(filepath.Join(*unitDir, "lchat-hooks@.service"), unitHooks)
	write(filepath.Join(*unitDir, "lchat-push.service"), unitPush)
	write(filepath.Join(*unitDir, "lchat-home.service"), unitHome)
	write(filepath.Join(*unitDir, "lchat-connect.service"), unitConnect)
	write(filepath.Join(*unitDir, "lchat-links.service"), unitLinks)
	write(filepath.Join(*unitDir, "lchat-control.service"), unitControl)
	write(filepath.Join(*unitDir, "lchat-cloud.service"), unitCloud)
	write(filepath.Join(*unitDir, "lchat-tunnel.service"), unitTunnel)
	write(filepath.Join(*unitDir, "lchat-update.service"), unitUpdate)
	write(filepath.Join(*unitDir, "lchat-update.timer"), unitUpdateTimer)
	write("/etc/tmpfiles.d/lchat.conf", tmpfilesConf)

	if err := ensureControlToken(); err != nil {
		die("bootstrap: control token: %v", err)
	}

	if err := systemctl("daemon-reload"); err != nil {
		die("bootstrap: %v", err)
	}
	if *noStart {
		fmt.Println("bootstrap: units installed (router not started; --no-start)")
		return
	}
	if err := systemctl("enable", "lchat-router"); err != nil {
		die("bootstrap: enable router: %v", err)
	}
	// restart, not `enable --now`: on a re-run over a live box (the installer's
	// update path) `--now` is a no-op for an already-active unit, silently
	// leaving the OLD router process serving the new binary's units. restart
	// also starts an inactive unit, so the fresh-box path is unchanged.
	if err := systemctl("restart", "lchat-router"); err != nil {
		die("bootstrap: start router: %v", err)
	}
	if err := systemctl("enable", "--now", "lchat-update.timer"); err != nil {
		die("bootstrap: enable update timer: %v", err)
	}
	fmt.Println("bootstrap: router installed and started (auto-update timer enabled)")
	fmt.Println("  next: lchat add-instance <host>")
}
