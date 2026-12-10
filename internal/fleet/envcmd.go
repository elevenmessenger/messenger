// `lchat env set` — amend an instance's /data/<host>.env in place, the
// operator-safe way. On a hardened box operators can't read or edit /data
// directly, and lchat-env-install replaces a file wholesale (right for
// service envs sourced from a vault note; wrong for instance envs, whose
// admin token must survive). This verb does the read-modify-write as root
// via the allowlisted binary, prints KEY NAMES ONLY (env values are tokens —
// they must never reach a transcript), and restarts what it changed.
//
// Born for the fetch-service flip (LCHAT_FETCH_URL=… across the fleet,
// docs/fetch.md § The client flip) but deliberately generic.

package fleet

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"lchat/internal/cli"
	"lchat/internal/dnsname"
	"lchat/internal/envfile"
	"lchat/internal/envvar"
	"lchat/internal/registry"
)

var envKeyRe = regexp.MustCompile(`^[A-Z][A-Z0-9_]*$`)

// RunEnv dispatches `lchat env <command>`, mirroring links.RunCmd's shape.
func RunEnv(args []string) {
	if len(args) < 1 {
		cli.Die(`usage: lchat env set <host>|--all KEY=VALUE [KEY=VALUE…]

  set     upsert KEY=VALUE lines in /data/<host>.env and restart the instance
          (--all: every registry instance except canaries; hibernating
          instances get the file now and pick it up on their next wake)
  export  print a space's env as KEY=VALUE lines, plus its web-push keys as
          LCHAT_VAPID_KEYS — SECRETS: pipe it somewhere, never to a terminal`)
	}
	switch args[0] {
	case "set":
		runEnvSet(args[1:])
	case "export":
		runEnvExport(args[1:])
	default:
		cli.Die("env: unknown command %q", args[0])
	}
}

func runEnvSet(args []string) {
	fs := flag.NewFlagSet("env set", flag.ExitOnError)
	registryPath := fs.String("registry", envvar.Or("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	all := fs.Bool("all", false, "apply to every instance in the registry (canaries excluded — they belong to their sessions)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))

	host := ""
	pairs := map[string]string{}
	for _, a := range fs.Args() {
		if k, v, ok := strings.Cut(a, "="); ok {
			if !envKeyRe.MatchString(k) {
				cli.Die("env set: %q is not an env KEY (A-Z, digits, underscores)", k)
			}
			pairs[k] = v
			continue
		}
		if host != "" {
			cli.Die("env set: one host (or --all), then KEY=VALUE pairs — got both %q and %q", host, a)
		}
		host = strings.ToLower(strings.TrimSpace(a))
	}
	if len(pairs) == 0 {
		cli.Die("env set: no KEY=VALUE pairs given")
	}
	if (*all && host != "") || (!*all && host == "") {
		cli.Die("env set: name one host, or --all — not both, not neither")
	}

	keys := make([]string, 0, len(pairs))
	for k := range pairs {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var hosts []string
	if *all {
		reg, err := registry.Open(*registryPath)
		if err != nil {
			cli.Die("env set: open registry: %v", err)
		}
		routes, err := reg.List()
		if err != nil {
			cli.Die("env set: %v", err)
		}
		for _, rt := range routes {
			// Services keep their own env contracts (vault-note wholesale via
			// lchat-env-install); canaries belong to their sessions.
			if rt.Kind != "instance" || rt.Canary {
				continue
			}
			hosts = append(hosts, rt.Host)
		}
		sort.Strings(hosts)
	} else {
		if !dnsname.Valid(host) {
			cli.Die("env set: invalid host %q", host)
		}
		hosts = []string{host}
	}

	for _, h := range hosts {
		if err := envSetOne(h, pairs); err != nil {
			// --all keeps going: one broken instance must not strand the rest
			// of a fleet rollout half-applied with no report of who's left.
			fmt.Printf("  %s: FAILED: %v\n", h, err)
			continue
		}
		unit := "lchat@" + h
		switch {
		case unitActive(unit):
			if err := systemctl("restart", unit); err != nil {
				fmt.Printf("  %s: env updated (%s) but restart failed: %v\n", h, strings.Join(keys, ", "), err)
				continue
			}
			fmt.Printf("  %s: set %s (restarted)\n", h, strings.Join(keys, ", "))
		default:
			// Hibernating (or simply stopped): the activator layers the env
			// file over each spawn, so the change rides the next wake — and an
			// AWAKE hibernating space is cycled onto it by the router's next
			// sweep (activator.go spawnKey).
			fmt.Printf("  %s: set %s (hibernating: applies at its next wake, or within a few minutes if awake)\n", h, strings.Join(keys, ", "))
		}
	}
}

// envSetOne upserts pairs into /data/<host>.env, preserving everything else
// (notably LCHAT_ADMIN_TOKEN — the whole reason this isn't a wholesale write)
// and the lchat service user's ownership.
func envSetOne(host string, pairs map[string]string) error {
	path := filepath.Join(instanceDataDir, host+".env")
	env, err := envfile.Read(path)
	if err != nil {
		return err
	}
	for k, v := range pairs {
		env[k] = v
	}
	if err := envfile.Write(path, env); err != nil {
		return err
	}
	return matchOwner(path, instanceDataDir)
}

// runEnvExport prints everything a space needs to run on another box that
// isn't already in its database: its env file, plus the web-push keypair the
// server keeps in <db>.vapid (outside the DB on purpose — the DB replicates
// to S3). ops carloku fleet move pipes this straight into the space's
// Carloku environment bundle; the output is secrets, so it is never meant
// for a terminal or a log.
func runEnvExport(args []string) {
	if len(args) != 1 || !dnsname.Valid(strings.ToLower(strings.TrimSpace(args[0]))) {
		cli.Die("usage: lchat env export <host>")
	}
	lines, err := envExport(instanceDataDir, strings.ToLower(strings.TrimSpace(args[0])))
	if err != nil {
		cli.Die("env export: %v", err)
	}
	for _, l := range lines {
		fmt.Println(l)
	}
}

// envExport is runEnvExport's testable core: sorted KEY=VALUE lines.
func envExport(dataDir, host string) ([]string, error) {
	env, err := envfile.Read(filepath.Join(dataDir, host+".env"))
	if err != nil {
		return nil, err
	}
	if len(env) == 0 {
		return nil, fmt.Errorf("no env for %s (is it on this box?)", host)
	}
	if b, err := os.ReadFile(filepath.Join(dataDir, host+".vapid")); err == nil {
		var k struct{ Public, Private string }
		if json.Unmarshal(b, &k) != nil || k.Public == "" || k.Private == "" {
			return nil, fmt.Errorf("%s.vapid is malformed — fix it before moving the space", host)
		}
		env["LCHAT_VAPID_KEYS"] = k.Public + ":" + k.Private
	} else if !os.IsNotExist(err) {
		return nil, fmt.Errorf("read %s.vapid: %v", host, err)
	}
	keys := make([]string, 0, len(env))
	for k := range env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]string, 0, len(keys))
	for _, k := range keys {
		// The same characters Carloku refuses in a config value: caught here,
		// before a move changes anything, rather than halfway through it.
		if strings.ContainsAny(env[k], "\n\r\x00\\'\"") {
			return nil, fmt.Errorf("%s holds a newline, NUL, backslash or quote — can't be carried as a platform config value", k)
		}
		out = append(out, k+"="+env[k])
	}
	return out, nil
}
