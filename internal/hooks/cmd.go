// `lchat hooks run` IS the webhook-ingest sidecar (issue #610,
// docs/webhooks.md) — run on the router box behind an `in.<host>` registry
// route, or anywhere for dev with -addr. Standing it up for an instance is
// `lchat add-hooks` (internal/fleet/addhooks.go).

package hooks

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"lchat/internal/bot"
	"lchat/internal/cli"
	"lchat/internal/envvar"
	"lchat/internal/listener"
)

func RunCmd(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, `usage: lchat hooks <command>

commands:
  run   run the webhook-ingest sidecar: accept inbound HTTP on the socket/addr,
        encrypt each request into a typed event, post it into its webhook's thread`)
		os.Exit(2)
	}
	switch args[0] {
	case "run":
		runSidecar(args[1:])
	default:
		cli.Die("hooks: unknown command %q", args[0])
	}
}

func runSidecar(args []string) {
	fs := flag.NewFlagSet("hooks run", flag.ExitOnError)
	base := fs.String("base", envvar.Or("LCHAT_BASE", ""), "instance URL (env: LCHAT_BASE)")
	session := fs.String("session", envvar.Or("LCHAT_SESSION", "hooks-session.json"), "service-identity session file (env: LCHAT_SESSION)")
	socket := fs.String("socket", envvar.Or("LCHAT_SOCKET", ""), "unix socket to serve on instead of -addr (env: LCHAT_SOCKET); how the router fronts in.<host>")
	addr := fs.String("addr", envvar.Or("ADDR", ""), "TCP listen address for local development (no router)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))

	if *base == "" {
		cli.Die("hooks run: set -base (or LCHAT_BASE) to your instance URL")
	}
	if *socket == "" && *addr == "" {
		cli.Die("hooks run: set -socket (production, behind the router) or -addr (dev)")
	}
	// Self-provision on first boot from the one-time invite add-hooks staged,
	// exactly like the bot sidecar (#806). The invite is env-only — a flag
	// would leak it into the process table.
	sess, err := bot.EnsureSession(strings.TrimRight(*base, "/"), *session, os.Getenv("LCHAT_INVITE"), "Webhooks", log.Printf)
	if err != nil {
		cli.Die("hooks run: %v", err)
	}
	if sess == nil {
		cli.Die("hooks run: no session at %s and no LCHAT_INVITE — run add-hooks (or mint an agent invite) first", *session)
	}

	sc := New(*base, sess, log.Printf)
	go sc.Run(context.Background(), DefaultPoll)

	ln, where, err := listener.Open(*addr, *socket)
	if err != nil {
		cli.Die("hooks run: %v", err)
	}
	log.Printf("hooks run: ingesting on %s for %s (%d webhook(s) at last poll)", where, *base, sc.Routes())
	srv := &http.Server{Handler: sc.Handler(), ReadHeaderTimeout: 10 * time.Second}
	if err := srv.Serve(ln); err != nil {
		cli.Die("hooks run: %v", err)
	}
}
