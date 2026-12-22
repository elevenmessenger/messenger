package main

import (
	"fmt"
	"os"
	"strings"
)

// 🤖 withServiceMode lets one binary run its shared services as Carloku
// apps. The platform launches an app's main process as
// `<binary> --socket <path> --db <path>` and nothing else — only sidecars
// get extra argv — so a service that only exists as a subcommand (`lchat
// cloud`, `lchat fetch run`…) can't be selected on the command line there.
// LCHAT_SERVICE, set in the app's config, picks it instead: when it's set
// and the process got only flags, the subcommand is prepended. An explicit
// subcommand always wins, so nothing changes for the router fleet's units.
func withServiceMode(args []string, service string) []string {
	service = strings.TrimSpace(service)
	if service == "" || (len(args) > 1 && !strings.HasPrefix(args[1], "-")) {
		return args
	}
	prefix, ok := serviceModes[service]
	if !ok {
		fmt.Fprintf(os.Stderr, "lchat: LCHAT_SERVICE=%q is not a service this binary runs (want one of: admin, cloud, fetch, links, tunnel)\n", service)
		os.Exit(2)
	}
	out := append([]string{args[0]}, prefix...)
	return append(out, args[1:]...)
}

// serviceModes maps LCHAT_SERVICE to the subcommand argv it stands for.
// 🤖 The tunnel gateway also needs LCHAT_TUNNEL_ROUTES=catchall on Carloku,
// so it publishes no router-registry rows (internal/tunnel/cmd.go).
var serviceModes = map[string][]string{
	"admin":  {"admin", "run"},
	"cloud":  {"cloud"},
	"fetch":  {"fetch", "run"},
	"links":  {"links", "run"},
	"tunnel": {"tunnel", "serve"},
}
