package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

// The control subcommands automate what an operator would otherwise do by hand to
// stand up an instance behind the router: mint the admin token, write the unit's
// EnvironmentFile, start the instance, register + reload the route. See
// docs/instance-router.md.

// Instance paths are fixed by the systemd units (deploy/systemd/lchat@.service),
// so the control commands use these constants rather than per-invocation flags
// that would silently diverge from where the instance actually listens + stores.
const (
	instanceDataDir   = "/data"      // <host>.db + <host>.env live here
	instanceSocketDir = "/run/lchat" // <host>.sock lives here
)

var hostnameRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$`)

// validHost reports whether h is a plausible DNS hostname. It's strict because
// <host> becomes a filename, a systemd instance name, and a unix socket path.
func validHost(h string) bool {
	return len(h) > 0 && len(h) <= 253 && hostnameRe.MatchString(h)
}

// checkSocketLen guards the unix sun_path limit (104 bytes on darwin/BSD, 108 on
// Linux — stay under the smaller so a path is portable). A too-long path fails at
// bind() with a cryptic error, so catch it early.
func checkSocketLen(path string) error {
	if len(path) >= 104 {
		return fmt.Errorf("socket path %q is too long (%d bytes; unix limit ~104)", path, len(path))
	}
	return nil
}

func die(format string, a ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
	os.Exit(1)
}

// reorderFlagsFirst moves positional args after all flags so the stdlib flag
// parser (which stops at the first positional) still sees every flag — letting
// `add-instance <host> --flag v` work as naturally as `--flag v <host>`.
func reorderFlagsFirst(fs *flag.FlagSet, args []string) []string {
	var flags, positional []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positional = append(positional, args[i+1:]...)
			break
		}
		if len(a) > 1 && a[0] == '-' {
			flags = append(flags, a)
			name := strings.TrimLeft(a, "-")
			if strings.IndexByte(name, '=') >= 0 {
				continue // --flag=value carries its own value
			}
			f := fs.Lookup(name)
			if f == nil {
				continue // unknown flag; let Parse report it
			}
			if bf, ok := f.Value.(interface{ IsBoolFlag() bool }); ok && bf.IsBoolFlag() {
				continue // bool flag takes no value
			}
			// Pull the value along, unless the next token is itself a flag (a
			// missing value) — let Parse report that rather than silently eating it.
			if i+1 < len(args) && !(len(args[i+1]) > 1 && args[i+1][0] == '-') {
				i++
				flags = append(flags, args[i])
			}
			continue
		}
		positional = append(positional, a)
	}
	return append(flags, positional...)
}

// runAddInstance: `lchat add-instance <host>` — mint token + env file, start the
// instance unit, register the route, reload the router.
func runAddInstance(args []string) {
	fs := flag.NewFlagSet("add-instance", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	unitTmpl := fs.String("unit", envOr("LCHAT_UNIT", "lchat@"), "systemd instance unit template prefix")
	routerUnit := fs.String("router-unit", envOr("LCHAT_ROUTER_UNIT", "lchat-router"), "router systemd unit to reload")
	adminToken := fs.String("admin-token", "", "import: use this admin token instead of minting a new one (preserves saved admin links when migrating an instance whose DB is already in place)")
	appStoreURL := fs.String("app-store-url", "", "per-instance LCHAT_APP_STORE_URL")
	homeOrigin := fs.String("home-origin", "", "per-instance LCHAT_HOME_ORIGIN")
	pushRelayURL := fs.String("push-relay-url", "", "per-instance LCHAT_PUSH_RELAY_URL")
	pushRelayToken := fs.String("push-relay-token", "", "per-instance LCHAT_PUSH_RELAY_TOKEN")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !validHost(host) {
		die("add-instance: invalid host %q (want a hostname like chat.example.com)", host)
	}
	socket := filepath.Join(instanceSocketDir, host+".sock")
	if err := checkSocketLen(socket); err != nil {
		die("add-instance: %v", err)
	}

	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("add-instance: open registry: %v", err)
	}
	if existing, err := reg.get(host); err != nil {
		die("add-instance: %v", err)
	} else if existing != nil && existing.Status == "ready" {
		die("add-instance: host %q already exists", host)
	}
	// A prior failed/creating attempt is overwritten on retry.

	// The instance stores only the token's hash, so this is the one chance to
	// capture the plaintext. Persist it (and per-instance config) to an
	// EnvironmentFile the unit reads — that keeps it recoverable via `admin-link`.
	// --admin-token imports an existing token (migration): the instance's boot
	// rewrites admin_token_hash from the env, so passing the old token over a
	// pre-placed migrated DB leaves the hash — and every saved admin link — intact.
	token := *adminToken
	if token == "" {
		var err error
		if token, err = randToken(); err != nil {
			die("add-instance: token: %v", err)
		}
	}
	env := map[string]string{"LCHAT_ADMIN_TOKEN": token}
	for k, v := range map[string]string{
		"LCHAT_APP_STORE_URL":    *appStoreURL,
		"LCHAT_HOME_ORIGIN":      *homeOrigin,
		"LCHAT_PUSH_RELAY_URL":   *pushRelayURL,
		"LCHAT_PUSH_RELAY_TOKEN": *pushRelayToken,
	} {
		if v != "" {
			env[k] = v
		}
	}
	envPath := filepath.Join(instanceDataDir, host+".env")
	if err := writeEnvFile(envPath, env); err != nil {
		die("add-instance: write env file: %v", err)
	}

	dbPath := filepath.Join(instanceDataDir, host+".db")
	route := Route{Host: host, Kind: "instance", Socket: socket, DBPath: dbPath, Status: "creating",
		AppStoreURL: *appStoreURL, HomeOrigin: *homeOrigin, PushRelayURL: *pushRelayURL}
	if err := reg.upsert(route); err != nil {
		die("add-instance: register: %v", err)
	}

	unit := *unitTmpl + host
	if err := systemctl("enable", "--now", unit); err != nil {
		markInstanceFailed(reg, host, unit, "start: "+err.Error())
		die("add-instance: start %s: %v", unit, err)
	}
	if err := waitHealthy(socket, 15*time.Second); err != nil {
		markInstanceFailed(reg, host, unit, "health: "+err.Error())
		die("add-instance: %v", err)
	}

	route.Status = "ready"
	if err := reg.upsert(route); err != nil {
		die("add-instance: mark ready: %v", err)
	}
	if err := systemctl("reload", *routerUnit); err != nil {
		die("add-instance: reload %s: %v (route added; run: systemctl reload %s)", *routerUnit, err, *routerUnit)
	}

	fmt.Printf("added %s\n  admin: https://%s/admin#token=%s\n  (recover later: lchat admin-link %s)\n", host, host, token, host)
}

// runAddService: `lchat add-service <host> --socket <path>` — front an
// externally-managed backend (the home server, push relay, or a third party's).
// Unlike an instance, the router only proxies it; it doesn't start or supervise
// the process. See docs/instance-router.md.
func runAddService(args []string) {
	fs := flag.NewFlagSet("add-service", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	socket := fs.String("socket", "", "unix socket the service already listens on (required)")
	routerUnit := fs.String("router-unit", envOr("LCHAT_ROUTER_UNIT", "lchat-router"), "router systemd unit to reload")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !validHost(host) {
		die("add-service: invalid host %q", host)
	}
	if *socket == "" {
		die("add-service: --socket <path> is required (where the service listens)")
	}
	if err := checkSocketLen(*socket); err != nil {
		die("add-service: %v", err)
	}
	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("add-service: open registry: %v", err)
	}
	if existing, err := reg.get(host); err != nil {
		die("add-service: %v", err)
	} else if existing != nil {
		die("add-service: host %q already exists (status %s)", host, existing.Status)
	}
	// The backend must already be up — the router only proxies it. Use a lax
	// reachability check (any HTTP response, redirects not followed): a service's
	// "/" may legitimately 3xx/4xx/5xx, unlike a messenger instance.
	if err := waitReachable(*socket, 10*time.Second); err != nil {
		die("add-service: %s not answering on %s: %v (start the service first)", host, *socket, err)
	}
	if err := reg.upsert(Route{Host: host, Kind: "service", Socket: *socket, Status: "ready"}); err != nil {
		die("add-service: register: %v", err)
	}
	if err := systemctl("reload", *routerUnit); err != nil {
		die("add-service: reload %s: %v (route added; run: systemctl reload %s)", *routerUnit, err, *routerUnit)
	}
	fmt.Printf("added service %s -> %s\n", host, *socket)
}

// runRemove: `lchat remove <host>` — stop routing a host. Data-safe by default:
// it deletes the route and reloads the router but leaves the instance running and
// its DB/env in place; --stop also stops+disables an instance's unit.
func runRemove(args []string) {
	fs := flag.NewFlagSet("remove", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	unitTmpl := fs.String("unit", envOr("LCHAT_UNIT", "lchat@"), "systemd instance unit template prefix")
	botUnit := fs.String("bot-unit", envOr("LCHAT_BOT_UNIT", "lchat-bot@"), "systemd bot unit template prefix")
	routerUnit := fs.String("router-unit", envOr("LCHAT_ROUTER_UNIT", "lchat-router"), "router systemd unit to reload")
	stop := fs.Bool("stop", false, "for an instance, also stop + disable its systemd unit (DB/env still kept)")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !validHost(host) {
		die("remove: invalid host %q", host)
	}
	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("remove: open registry: %v", err)
	}
	rt, err := reg.get(host)
	if err != nil {
		die("remove: %v", err)
	}
	if rt == nil {
		die("remove: unknown host %q", host)
	}
	if err := reg.delete(host); err != nil {
		die("remove: %v", err)
	}
	if err := systemctl("reload", *routerUnit); err != nil {
		die("remove: reload %s: %v", *routerUnit, err)
	}
	if *stop && rt.Kind == "instance" {
		_ = systemctl("disable", "--now", *botUnit+host) // best-effort: a sidecar may not exist
		if err := systemctl("disable", "--now", *unitTmpl+host); err != nil {
			fmt.Printf("removed %s (route deleted), but stopping the unit failed: %v\n", host, err)
			return
		}
		fmt.Printf("removed %s (route deleted, instance + sidecar stopped; DB/env kept in place)\n", host)
		return
	}
	fmt.Printf("removed %s (route deleted, router reloaded)\n", host)
	if rt.Kind == "instance" {
		fmt.Printf("  note: instance %s%s is still running and its DB/env remain; pass --stop to stop it\n", *unitTmpl, host)
	}
}

// runInstances: `lchat instances` — the route/status table.
func runInstances(args []string) {
	fs := flag.NewFlagSet("instances", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	_ = fs.Parse(reorderFlagsFirst(fs, args))
	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("instances: %v", err)
	}
	routes, err := reg.list()
	if err != nil {
		die("instances: %v", err)
	}
	if len(routes) == 0 {
		fmt.Println("(no routes)")
		return
	}
	fmt.Printf("%-34s %-9s %-9s %s\n", "HOST", "KIND", "STATUS", "SOCKET")
	for _, r := range routes {
		fmt.Printf("%-34s %-9s %-9s %s\n", r.Host, r.Kind, r.Status, r.Socket)
		if r.LastError != "" {
			fmt.Printf("  last error: %s\n", r.LastError)
		}
	}
}

// runAdminLink: `lchat admin-link <host>` — recover the admin link from the
// instance's EnvironmentFile (the DB holds only the token's hash).
func runAdminLink(args []string) {
	fs := flag.NewFlagSet("admin-link", flag.ExitOnError)
	_ = fs.Parse(reorderFlagsFirst(fs, args))
	host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
	if !validHost(host) {
		die("admin-link: invalid host %q", host)
	}
	envPath := filepath.Join(instanceDataDir, host+".env")
	env, err := readEnvFile(envPath)
	if err != nil {
		die("admin-link: %v", err)
	}
	tok := env["LCHAT_ADMIN_TOKEN"]
	if tok == "" {
		die("admin-link: no LCHAT_ADMIN_TOKEN in %s", envPath)
	}
	fmt.Printf("https://%s/admin#token=%s\n", host, tok)
}

// runDeploy: `lchat deploy <host>` (or --all) — restart the instance on the new
// on-disk binary. SIGTERM drains it gracefully and the router retries dials across
// the brief gap, so the swap drops no requests. Ship the new binary first (scp +
// atomic mv over /opt/lchat/lchat); deploy then rolls it in. See
// docs/instance-router.md.
func runDeploy(args []string) {
	fs := flag.NewFlagSet("deploy", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	unitTmpl := fs.String("unit", envOr("LCHAT_UNIT", "lchat@"), "systemd instance unit template prefix")
	all := fs.Bool("all", false, "deploy every instance, one at a time")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("deploy: open registry: %v", err)
	}

	var hosts []string
	if *all {
		routes, err := reg.list()
		if err != nil {
			die("deploy: %v", err)
		}
		for _, r := range routes {
			if r.Kind == "instance" {
				hosts = append(hosts, r.Host)
			}
		}
	} else {
		h := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
		if !validHost(h) {
			die("deploy: invalid host %q (or pass --all)", h)
		}
		hosts = []string{h}
	}
	if len(hosts) == 0 {
		die("deploy: no instances to deploy")
	}

	for _, host := range hosts {
		rt, err := reg.get(host)
		if err != nil {
			die("deploy %s: %v", host, err)
		}
		if rt == nil {
			die("deploy %s: unknown host (run add-instance first)", host)
		}
		if rt.Kind != "instance" {
			die("deploy %s: not an instance (kind %q) — only messenger instances are deployed", host, rt.Kind)
		}
		if err := systemctl("restart", *unitTmpl+host); err != nil {
			die("deploy %s: restart: %v", host, err)
		}
		// rt.Socket is what the router actually dials (stored at add-instance time),
		// so health-check exactly that rather than recomputing a path.
		if err := waitHealthy(rt.Socket, 20*time.Second); err != nil {
			die("deploy %s: %v", host, err)
		}
		fmt.Printf("deployed %s\n", host)
	}
}

// waitHealthy blocks until the instance answers an HTTP request on its socket, or
// the timeout elapses. It retries, so it's robust to the restart window (socket
// briefly absent, or a stale socket left by an abruptly-killed old process) — and
// a broken new binary that never becomes healthy fails the deploy before `--all`
// rolls it to the rest of the fleet.
func waitHealthy(socket string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	client := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			},
		},
	}
	var last error
	for time.Now().Before(deadline) {
		resp, err := client.Get("http://lchat/")
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode < 500 {
				return nil
			}
			last = fmt.Errorf("unhealthy: HTTP %d", resp.StatusCode)
		} else {
			last = err
		}
		time.Sleep(150 * time.Millisecond)
	}
	return fmt.Errorf("instance not healthy within %s: %v", timeout, last)
}

// waitReachable blocks until the backend accepts a connection and returns any HTTP
// response on its socket, or the timeout elapses. Unlike waitHealthy it accepts any
// status and does not follow redirects — a sibling service's "/" may 3xx/4xx/5xx yet
// still be up; only a failure to connect means "not up".
func waitReachable(socket string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	client := &http.Client{
		Timeout:       3 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			},
		},
	}
	var last error
	for time.Now().Before(deadline) {
		resp, err := client.Get("http://svc/")
		if err == nil {
			resp.Body.Close()
			return nil // any HTTP response means the backend is listening
		}
		last = err
		time.Sleep(150 * time.Millisecond)
	}
	return fmt.Errorf("backend not reachable within %s: %v", timeout, last)
}

// --- helpers ---------------------------------------------------------------

func systemctl(args ...string) error {
	out, err := exec.Command("systemctl", args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemctl %s: %v: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}
	return nil
}

// writeEnvFile writes KEY=value lines (sorted for a stable file) at 0600 — it
// holds the admin token, so it's operator-secret, like the platform env it
// replaces.
func writeEnvFile(path string, kv map[string]string) error {
	keys := make([]string, 0, len(kv))
	for k := range kv {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		fmt.Fprintf(&b, "%s=%s\n", k, kv[k])
	}
	return os.WriteFile(path, []byte(b.String()), 0o600)
}

// readEnvFile parses a KEY=value EnvironmentFile (blank lines and #comments
// ignored).
func readEnvFile(path string) (map[string]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	m := map[string]string{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if k, v, ok := strings.Cut(line, "="); ok {
			m[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	return m, sc.Err()
}

// markInstanceFailed handles a partial add-instance: stop + disable the unit (so it
// can't crash-loop) and record status=failed + last_error for `lchat instances`,
// all best-effort. The env file and DB are KEPT — the env file is the only copy of
// the admin token (the DB stores just its hash), so removing it could strand a
// still-running instance with an unrecoverable token. add-instance overwrites a
// non-ready route on retry, so the failed row doesn't block a re-run.
func markInstanceFailed(reg *Registry, host, unit, reason string) {
	_ = systemctl("disable", "--now", unit)
	if r, err := reg.get(host); err == nil && r != nil {
		r.Status = "failed"
		r.LastError = reason
		_ = reg.upsert(*r)
	}
}
