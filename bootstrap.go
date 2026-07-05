package main

import (
	_ "embed"
	"flag"
	"fmt"
	"os"
	"path/filepath"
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

// The push relay + home server are optional sibling services (one each per box).
// Their units install alongside the rest but stay inert until enabled with a
// /data/{push,home}.env present, so a box that runs neither is unaffected.
//
//go:embed deploy/systemd/lchat-push.service
var unitPush string

//go:embed deploy/systemd/lchat-home.service
var unitHome string

// tmpfilesConf keeps /run/lchat across reboots (/run is tmpfs); bootstrap also
// creates it now.
const tmpfilesConf = "d /run/lchat 0710 root root -\n"

// runBootstrap installs the systemd units + runtime dir and starts the router, so
// provisioning a fresh box is one command after the binary is copied to
// /opt/lchat/lchat. Idempotent — safe to re-run. See docs/instance-router.md.
func runBootstrap(args []string) {
	fs := flag.NewFlagSet("bootstrap", flag.ExitOnError)
	dataDir := fs.String("data-dir", "/data", "dir for per-instance DBs, env files, the registry, and the acme cache")
	unitDir := fs.String("unit-dir", "/etc/systemd/system", "systemd unit directory")
	noStart := fs.Bool("no-start", false, "install units but don't enable/start the router")
	_ = fs.Parse(args)

	for _, d := range []string{*dataDir, filepath.Join(*dataDir, "acme"), "/run/lchat"} {
		if err := os.MkdirAll(d, 0o750); err != nil {
			die("bootstrap: mkdir %s: %v", d, err)
		}
	}
	if err := os.Chmod("/run/lchat", 0o710); err != nil {
		die("bootstrap: chmod /run/lchat: %v", err)
	}

	write := func(path, content string) {
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			die("bootstrap: write %s: %v", path, err)
		}
		fmt.Printf("  wrote %s\n", path)
	}
	write(filepath.Join(*unitDir, "lchat-router.service"), unitRouter)
	write(filepath.Join(*unitDir, "lchat@.service"), unitInstance)
	write(filepath.Join(*unitDir, "lchat-bot@.service"), unitBot)
	write(filepath.Join(*unitDir, "lchat-push.service"), unitPush)
	write(filepath.Join(*unitDir, "lchat-home.service"), unitHome)
	write("/etc/tmpfiles.d/lchat.conf", tmpfilesConf)

	if err := systemctl("daemon-reload"); err != nil {
		die("bootstrap: %v", err)
	}
	if *noStart {
		fmt.Println("bootstrap: units installed (router not started; --no-start)")
		return
	}
	if err := systemctl("enable", "--now", "lchat-router"); err != nil {
		die("bootstrap: start router: %v", err)
	}
	fmt.Println("bootstrap: router installed and started")
	fmt.Println("  next: lchat add-instance <host>")
}
