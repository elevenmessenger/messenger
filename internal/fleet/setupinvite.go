package fleet

import (
	"flag"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"

	"lchat/internal/cli"
	"lchat/internal/dnsname"
	"lchat/internal/envfile"
	"lchat/internal/links"
	"lchat/internal/setupinvite"
)

// RunSetupInvite: `lchat setup-invite <host>` mints a fresh setup link for an
// instance on this box (reading its admin token from /data/<host>.env), for when
// the one add-instance printed was lost before it was claimed. With --url and
// --token it targets any reachable instance instead (local dev).
func RunSetupInvite(args []string) {
	fs := flag.NewFlagSet("setup-invite", flag.ExitOnError)
	url := fs.String("url", "", "instance base URL (dev; e.g. http://127.0.0.1:1747) — with --token, bypasses the on-box env lookup")
	token := fs.String("token", "", "admin token to authenticate the mint (with --url)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))

	if *url != "" || *token != "" {
		if *url == "" || *token == "" {
			cli.Die("setup-invite: --url and --token go together")
		}
		link, err := setupinvite.Mint(http.DefaultClient, strings.TrimRight(*url, "/"), strings.TrimRight(*url, "/"), *token)
		if err != nil {
			cli.Die("setup-invite: %v", err)
		}
		fmt.Println(link)
		return
	}

	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !dnsname.Valid(host) {
		cli.Die("setup-invite: invalid host %q (or pass --url + --token)", host)
	}
	env, err := envfile.Read(filepath.Join(instanceDataDir, host+".env"))
	if err != nil {
		cli.Die("setup-invite: %v", err)
	}
	tok := env["LCHAT_ADMIN_TOKEN"]
	if tok == "" {
		cli.Die("setup-invite: no LCHAT_ADMIN_TOKEN in env for %s", host)
	}
	socket := filepath.Join(instanceSocketDir, host+".sock")
	link, err := setupinvite.Mint(socketClient(socket), "http://lchat", "https://"+host, tok)
	if err != nil {
		// A hibernating instance may live (or be asleep) on a mesh peer — the
		// local socket then has nobody behind it, ever. Same fallback the
		// create path uses (control.go): mint through the public router hop,
		// which wakes the instance on whichever box owns it; the replicated
		// env means it holds this same admin token.
		pubLink, perr := mintPublicSetupInvite(host, tok)
		if perr != nil {
			cli.Die("setup-invite: socket: %v; public: %v", err, perr)
		}
		link = pubLink
	}
	// 🤖 A person copies this by hand, so print the short 11ch.at form when the
	// apex serves it (docs/short-links.md). The provisioner's setup_link stays
	// long: home and the native create-a-space flow consume it programmatically.
	fmt.Println(links.ShortenSetupLink(link, links.InstanceGate.Enabled))
}
