package main

import (
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"syscall"
	"testing"
	"time"

	"lchat/internal/registry"
)

func TestFlagsAfterPositional(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	socket := fs.String("socket", "", "")
	all := fs.Bool("all", false, "")
	// host BEFORE the flags — the natural order that the stdlib parser drops.
	if err := fs.Parse(reorderFlagsFirst(fs, []string{"chat.example.com", "--socket", "/x.sock", "--all"})); err != nil {
		t.Fatalf("parse: %v", err)
	}
	if *socket != "/x.sock" {
		t.Errorf("socket = %q, want /x.sock", *socket)
	}
	if !*all {
		t.Error("all = false, want true")
	}
	if fs.Arg(0) != "chat.example.com" {
		t.Errorf("Arg(0) = %q, want chat.example.com", fs.Arg(0))
	}
}

func TestReorderDoesNotPullFlagAsValue(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	fs.String("socket", "", "")
	fs.String("router-unit", "", "")
	// --socket is given no value (next token is another flag); reorder must not
	// swallow --router-unit as --socket's value.
	out := reorderFlagsFirst(fs, []string{"host", "--socket", "--router-unit", "foo"})
	if !strings.Contains(strings.Join(out, " "), "--router-unit foo") {
		t.Errorf("reorder paired a flag as a value: %v", out)
	}
}

func TestCheckSocketLen(t *testing.T) {
	if err := checkSocketLen("/run/lchat/chat.example.com.sock"); err != nil {
		t.Errorf("short path: unexpected error %v", err)
	}
	long := "/run/lchat/" + strings.Repeat("a", 120) + ".sock"
	if err := checkSocketLen(long); err == nil {
		t.Error("long path: expected error, got nil")
	}
}

// The register/materialize seam must be pure refactor: running the two named
// steps by hand ends in exactly the state `lchat add-instance` produces.
func TestRegisterThenMaterializeMatchesAddInstance(t *testing.T) {
	reg := controlTestEnv(t)

	composed, err := addInstance(reg, addInstanceOpts{Host: "composed.example.com"})
	if err != nil {
		t.Fatalf("addInstance: %v", err)
	}

	route, token, err := registerInstance(reg, addInstanceOpts{Host: "split.example.com"})
	if err != nil {
		t.Fatalf("register: %v", err)
	}
	// After register alone the space exists but nothing runs: a "creating" row,
	// no env file (the token's only persistent home is written by materialize).
	if rt, err := reg.Get("split.example.com"); err != nil || rt == nil || rt.Status != "creating" {
		t.Fatalf("after register, route = %+v, err %v; want status creating", rt, err)
	}
	if _, err := os.Stat(filepath.Join(instanceDataDir, "split.example.com.env")); !os.IsNotExist(err) {
		t.Error("register wrote the env file — that's materialize's job")
	}
	split, err := materializeInstance(reg, route, token, addInstanceOpts{Host: "split.example.com"})
	if err != nil {
		t.Fatalf("materialize: %v", err)
	}

	// Both paths yield a ready route with the same host-independent shape…
	for _, host := range []string{"composed.example.com", "split.example.com"} {
		res := composed
		if host == "split.example.com" {
			res = split
		}
		rt, err := reg.Get(host)
		if err != nil || rt == nil {
			t.Fatalf("get(%s): %+v, %v", host, rt, err)
		}
		if rt.Status != "ready" || rt.Kind != "instance" || rt.Version == "" {
			t.Errorf("%s: route = %+v, want ready instance with a version", host, *rt)
		}
		// …an env file holding the admin token the result reports…
		env, err := readEnvFile(filepath.Join(instanceDataDir, host+".env"))
		if err != nil {
			t.Fatalf("read env %s: %v", host, err)
		}
		if env["LCHAT_ADMIN_TOKEN"] != res.AdminToken {
			t.Errorf("%s: env token != result token", host)
		}
		// …and a setup link minted against the started instance.
		if !strings.HasPrefix(res.SetupLink, "https://"+host+"/join/setup#") {
			t.Errorf("%s: setup link = %q", host, res.SetupLink)
		}
	}

	// Field-for-field, the two routes differ only in what derives from the host
	// (paths, sockets) and the create timestamp.
	a, _ := reg.Get("composed.example.com")
	b, _ := reg.Get("split.example.com")
	for _, rt := range []*registry.Route{a, b} {
		rt.Host, rt.Socket, rt.DBPath, rt.CreatedAt = "", "", "", 0
	}
	if !reflect.DeepEqual(*a, *b) {
		t.Errorf("routes diverge:\n composed %+v\n split    %+v", *a, *b)
	}
}

// register() carries the geo/co-op placement seams onto the row, and
// materialize preserves them through its ready upsert. Nothing else may key on
// them yet — this test pins only the plumbing.
// `lchat add-instance --home-region <r>` records the region on the new route
// (multi-edge Phase 1): the flag flows through addInstanceOpts.HomeRegion into
// the registry row the mesh later places by, with surrounding whitespace
// trimmed. Exercises the real CLI entry point (runAddInstance) over the shared
// controlTestEnv fakes.
func TestAddInstanceHomeRegionFlag(t *testing.T) {
	_ = controlTestEnv(t) // fakes: systemd (binds the socket), self-stage, dirs, public-ready
	regPath := filepath.Join(t.TempDir(), "registry.db")

	runAddInstance([]string{"region.example.com", "--home-region", "  ie  ", "--registry", regPath})

	reg, err := registry.Open(regPath)
	if err != nil {
		t.Fatal(err)
	}
	rt, err := reg.Get("region.example.com")
	if err != nil || rt == nil {
		t.Fatalf("route = %+v, err %v", rt, err)
	}
	if rt.HomeRegion != "ie" {
		t.Errorf("home_region = %q, want ie (flag value, trimmed)", rt.HomeRegion)
	}
}

func TestRegisterAcceptsRegionProvider(t *testing.T) {
	reg := controlTestEnv(t)

	opts := addInstanceOpts{Host: "geo.example.com", HomeRegion: "eu-central-1", Provider: "hetzner"}
	route, token, err := registerInstance(reg, opts)
	if err != nil {
		t.Fatalf("register: %v", err)
	}
	if rt, _ := reg.Get("geo.example.com"); rt == nil || rt.HomeRegion != "eu-central-1" || rt.Provider != "hetzner" {
		t.Fatalf("after register, route = %+v, want home_region/provider recorded", rt)
	}
	if _, err := materializeInstance(reg, route, token, opts); err != nil {
		t.Fatalf("materialize: %v", err)
	}
	rt, _ := reg.Get("geo.example.com")
	if rt == nil || rt.Status != "ready" || rt.HomeRegion != "eu-central-1" || rt.Provider != "hetzner" {
		t.Errorf("after materialize, route = %+v, want placement preserved on the ready row", rt)
	}
}

// The class→interval mapping is the ladder's contract: stream (and the unset
// "" every pre-ladder registry row reads as) keeps litestream's default, and
// the coarser classes stretch it — never the other way around.
func TestReplicationSyncInterval(t *testing.T) {
	for class, want := range map[string]time.Duration{
		"":                          0,
		registry.ReplicationStream:  0,
		registry.ReplicationBatched: 5 * time.Minute,
		registry.ReplicationDaily:   24 * time.Hour,
	} {
		if got := registry.SyncInterval(class); got != want {
			t.Errorf("replicationSyncInterval(%q) = %v, want %v", class, got, want)
		}
	}
	for _, ok := range []string{"", "stream", "batched", "daily"} {
		if !registry.ValidReplication(ok) {
			t.Errorf("validReplication(%q) = false, want true", ok)
		}
	}
	for _, bad := range []string{"hourly", "Stream", "off"} {
		if registry.ValidReplication(bad) {
			t.Errorf("validReplication(%q) = true, want false", bad)
		}
	}
}

// `add-instance --hibernate` produces a registered, unmaterialized-but-
// spawnable route: everything the activator's spawn needs at first wake (the
// env file with the admin token, a staged binary behind the live symlink, a
// ready+flagged route with the router reloaded) and nothing systemd (no unit
// enabled, no add-time health check, no DB — the first wake boots fresh). The
// public-readiness probe doubles as that first wake — simulated here by
// binding the socket when it fires — and the setup-invite mint rides the
// woken socket, so the space is claimable the moment add-instance returns.
func TestAddInstanceHibernate(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "hib.example.com"

	// Replace the harness's systemd fake with a pure recorder: the hibernating
	// path must never enable a unit, so nothing here binds the socket for it.
	var calls []string
	systemctl = func(args ...string) error {
		calls = append(calls, strings.Join(args, " "))
		return nil
	}
	// Play the router+activator: the readiness probe is the first request, and
	// the wake it triggers binds the instance socket — answering the health
	// check and the invite mint like a freshly spawned child would.
	confirmPublicReady = func(h, _ string) {
		calls = append(calls, "confirm "+h)
		ln, err := net.Listen("unix", filepath.Join(instanceSocketDir, h+".sock"))
		if err != nil {
			t.Errorf("bind woken socket: %v", err)
			return
		}
		mux := http.NewServeMux()
		mux.HandleFunc("GET /", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) })
		mux.HandleFunc("POST /api/admin/key-invites", func(w http.ResponseWriter, r *http.Request) {
			writeJSON(w, 200, map[string]any{"ok": true})
		})
		srv := &http.Server{Handler: mux}
		go srv.Serve(ln)
		t.Cleanup(func() { srv.Close() })
	}

	res, err := addInstance(reg, addInstanceOpts{Host: host, Hibernate: true})
	if err != nil {
		t.Fatalf("addInstance --hibernate: %v", err)
	}

	// Registered: ready, flagged, under version management.
	rt, err := reg.Get(host)
	if err != nil || rt == nil {
		t.Fatalf("route = %+v, %v", rt, err)
	}
	if rt.Status != "ready" || !rt.Hibernate || rt.Version == "" {
		t.Errorf("route = %+v, want a ready hibernating instance with a version", *rt)
	}

	// Spawnable: the env file holds the admin token (the spawn's env layering
	// and every saved admin link depend on it)…
	env, err := readEnvFile(filepath.Join(instanceDataDir, host+".env"))
	if err != nil {
		t.Fatalf("read env: %v", err)
	}
	if env["LCHAT_ADMIN_TOKEN"] != res.AdminToken {
		t.Error("env token != result token")
	}
	// …and the live symlink resolves to a staged binary (the spawn execs it).
	if ver, err := liveVersion(host); err != nil || ver == "" {
		t.Errorf("live symlink not staged: ver=%q err=%v", ver, err)
	}

	// Unmaterialized: no unit, no DB; the router WAS reloaded (the route must
	// serve before any request can wake it) and only then probed.
	reloadIdx, confirmIdx := -1, -1
	for i, c := range calls {
		if strings.HasPrefix(c, "enable ") {
			t.Errorf("a systemd unit was touched: %q", c)
		}
		if c == "reload lchat-router" {
			reloadIdx = i
		}
		if c == "confirm "+host {
			confirmIdx = i
		}
	}
	if reloadIdx == -1 || confirmIdx == -1 || confirmIdx < reloadIdx {
		t.Errorf("want router reload before the wake probe, got calls %v", calls)
	}
	if _, err := os.Stat(filepath.Join(instanceDataDir, host+".db")); !os.IsNotExist(err) {
		t.Error("a DB was created — the first wake should boot fresh")
	}

	// Claimable: the setup link was minted through the woken socket.
	if !strings.HasPrefix(res.SetupLink, "https://"+host+"/join/setup#") {
		t.Errorf("setup link = %q (err %v)", res.SetupLink, res.SetupErr)
	}
}

// The flip-on ordering (hibernateOn): flag first — it's inert until a reload —
// then the unit stops BEFORE the router reloads (a wake must be able to bind
// the socket), then the warm request closes the gap. A crash at any seam
// leaves the host serveable.
func TestHibernateOnOrdering(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "flip-on.example.com"
	if _, err := addInstance(reg, addInstanceOpts{Host: host}); err != nil {
		t.Fatalf("addInstance: %v", err)
	}

	var calls []string
	flagAtDisable, flagAtReload := false, false
	systemctl = func(args ...string) error {
		call := strings.Join(args, " ")
		calls = append(calls, call)
		rt, _ := reg.Get(host)
		switch call {
		case "disable --now lchat@" + host:
			flagAtDisable = rt.Hibernate
		case "reload lchat-router":
			flagAtReload = rt.Hibernate
		}
		return nil
	}
	confirmPublicReady = func(h, _ string) { calls = append(calls, "confirm "+h) }

	rt, _ := reg.Get(host)
	if err := hibernateOn(reg, rt, "lchat@", "lchat-bot@", "lchat-router"); err != nil {
		t.Fatalf("hibernateOn: %v", err)
	}

	want := []string{"disable --now lchat@" + host, "reload lchat-router", "confirm " + host}
	if !reflect.DeepEqual(calls, want) {
		t.Errorf("flip-on sequence = %v, want %v", calls, want)
	}
	if !flagAtDisable || !flagAtReload {
		t.Errorf("flag not set before unit stop/reload (disable=%v reload=%v) — a crash mid-flip would strand the ordering", flagAtDisable, flagAtReload)
	}
	if got, _ := reg.Get(host); got == nil || !got.Hibernate {
		t.Error("flag not set after flip-on")
	}
}

// The flip-off ordering (hibernateOff): flag cleared, router reloaded (which
// makes the activator release the host), and the unit started ONLY after the
// activator's child has let the socket go — verified by a fake child that
// holds the socket until the reload lands, releasing it a beat later like the
// real (asynchronous) reconcile.
func TestHibernateOffOrdering(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "flip-off.example.com"
	sock := filepath.Join(instanceSocketDir, host+".sock")
	if err := reg.Upsert(registry.Route{Host: host, Kind: "instance", Socket: sock, Status: "ready", Hibernate: true}); err != nil {
		t.Fatal(err)
	}

	// The fake activator child, awake and holding the socket.
	child, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	childSrv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) })}
	go childSrv.Serve(child)
	t.Cleanup(func() { childSrv.Close() })

	var calls []string
	systemctl = func(args ...string) error {
		call := strings.Join(args, " ")
		calls = append(calls, call)
		switch {
		case call == "reload lchat-router":
			// The reconcile's release is asynchronous inside the router
			// process — model that: the child lets go a beat after the reload.
			go func() {
				time.Sleep(300 * time.Millisecond)
				childSrv.Close()
			}()
		case call == "enable --now lchat@"+host:
			// The ordering crux: by unit-start time the child must be gone…
			if c, err := net.DialTimeout("unix", sock, 100*time.Millisecond); err == nil {
				c.Close()
				t.Error("unit started while the activator's child still held the socket")
			}
			// …and the flag off, so systemd unambiguously owns the host.
			if rt, _ := reg.Get(host); rt.Hibernate {
				t.Error("unit started with the hibernate flag still set")
			}
			// Bind like a started unit would (clearing the stale socket file
			// first, as the instance's listen() does), so waitHealthy passes.
			_ = os.Remove(sock)
			ln, err := net.Listen("unix", sock)
			if err != nil {
				return err
			}
			srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) })}
			go srv.Serve(ln)
			t.Cleanup(func() { srv.Close() })
		}
		return nil
	}

	rt, _ := reg.Get(host)
	if err := hibernateOff(reg, rt, "lchat@", "lchat-bot@", "lchat-router"); err != nil {
		t.Fatalf("hibernateOff: %v", err)
	}
	want := []string{"reload lchat-router", "enable --now lchat@" + host}
	if !reflect.DeepEqual(calls, want) {
		t.Errorf("flip-off sequence = %v, want %v", calls, want)
	}
	if got, _ := reg.Get(host); got == nil || got.Hibernate {
		t.Error("flag still set after flip-off")
	}
}

// A host with a bot sidecar staged (its -bot.env exists) hands the sidecar
// over at the hibernate flips: --on disables the always-on unit BEFORE the
// router reload (the activator co-spawns from then on; a systemd sidecar and
// a co-spawned one would double every bot reply), and --off re-enables it
// LAST — only after the instance unit is healthy, add-bot's "instance first"
// bootstrap order. A host without one (the two ordering tests above) never
// touches the bot unit.
func TestHibernateFlipHandsSidecarUnitOver(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "flip-bots.example.com"
	sock := filepath.Join(instanceSocketDir, host+".sock")
	if err := reg.Upsert(registry.Route{Host: host, Kind: "instance", Socket: sock, Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	// The instance env (hibernateOn chowns it) and the sidecar staging —
	// exactly what add-instance + add-bot leave on disk.
	if err := os.WriteFile(filepath.Join(instanceDataDir, host+".env"), []byte("LCHAT_ADMIN_TOKEN=t\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(botEnvPath(host), []byte("LCHAT_BASE=https://"+host+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(botSessionDir(host), 0o750); err != nil {
		t.Fatal(err)
	}

	var calls []string
	systemctl = func(args ...string) error {
		call := strings.Join(args, " ")
		calls = append(calls, call)
		if call == "enable --now lchat@"+host {
			// Bind like a started unit so hibernateOff's health check passes.
			ln, err := net.Listen("unix", sock)
			if err != nil {
				return err
			}
			srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) })}
			go srv.Serve(ln)
			t.Cleanup(func() { srv.Close() })
		}
		return nil
	}

	rt, _ := reg.Get(host)
	if err := hibernateOn(reg, rt, "lchat@", "lchat-bot@", "lchat-router"); err != nil {
		t.Fatalf("hibernateOn: %v", err)
	}
	wantOn := []string{"disable --now lchat@" + host, "disable --now lchat-bot@" + host, "reload lchat-router"}
	if !reflect.DeepEqual(calls, wantOn) {
		t.Errorf("flip-on sequence = %v, want %v", calls, wantOn)
	}

	calls = nil
	rt, _ = reg.Get(host)
	if err := hibernateOff(reg, rt, "lchat@", "lchat-bot@", "lchat-router"); err != nil {
		t.Fatalf("hibernateOff: %v", err)
	}
	wantOff := []string{"reload lchat-router", "enable --now lchat@" + host, "enable --now lchat-bot@" + host}
	if !reflect.DeepEqual(calls, wantOff) {
		t.Errorf("flip-off sequence = %v, want %v", calls, wantOff)
	}
}

// waitSocketQuiet is the flip-off's release observation: quiet means no
// listener (dial failure), whether or not the socket file lingers.
func TestWaitSocketQuiet(t *testing.T) {
	sock := tmpSock(t)
	// No listener: quiet immediately.
	if err := waitSocketQuiet(sock, time.Second); err != nil {
		t.Errorf("no listener: %v, want quiet", err)
	}
	// A held listener: not quiet — the bounded wait must report it.
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if err := waitSocketQuiet(sock, 400*time.Millisecond); err == nil {
		t.Error("live listener reported quiet — the flip-off would start a unit against a live child")
	}
}

// matchOwner hands a root-written env file to the service user (the owner of
// /data) so the router's activator can read it at wake time — the bug the
// production canary's first wake hit. Unprivileged test: same-owner is a
// clean no-op and the owners really do match afterwards.
func TestMatchOwner(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "x.env")
	if err := os.WriteFile(path, []byte("A=b\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := matchOwner(path, dir); err != nil {
		t.Fatalf("matchOwner: %v", err)
	}
	ds, _ := os.Stat(dir)
	fs, _ := os.Stat(path)
	if ds.Sys().(*syscall.Stat_t).Uid != fs.Sys().(*syscall.Stat_t).Uid {
		t.Fatalf("owner mismatch after matchOwner")
	}
}

// The flip-window guard: while the box-wide litestream config still tracks a
// host's DB, flipping it on must stop before touching the unit — two
// replicators share one meta dir and corrupt it (hit live on the first real
// flip). The flag must already be SET when the guard fires, because the
// operator's fix (re-running the backup script, which excludes hibernate=1
// hosts) depends on it — and the flag is inert until the reload the guard
// prevents.
func TestHibernateOnRefusesWhileBoxLitestreamTracks(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "flip-guard.example.com"
	if _, err := addInstance(reg, addInstanceOpts{Host: host}); err != nil {
		t.Fatalf("addInstance: %v", err)
	}

	conf := filepath.Join(t.TempDir(), "litestream.yml")
	body := "dbs:\n  - path: " + filepath.Join(instanceDataDir, host+".db") + "\n"
	if err := os.WriteFile(conf, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("LCHAT_LITESTREAM_CONFIG", conf)

	var calls []string
	systemctl = func(args ...string) error {
		calls = append(calls, strings.Join(args, " "))
		return nil
	}
	confirmPublicReady = func(string, string) { t.Fatal("must not warm while guarded") }

	rt, _ := reg.Get(host)
	err := hibernateOn(reg, rt, "lchat@", "lchat-bot@", "lchat-router")
	if err == nil || !strings.Contains(err.Error(), "fleet-backup.sh") {
		t.Fatalf("want the re-run-fleet-backup refusal, got %v", err)
	}
	if len(calls) != 0 {
		t.Fatalf("guarded flip touched systemd: %v", calls)
	}
	if got, _ := reg.Get(host); !got.Hibernate {
		t.Fatalf("flag must be set when the guard fires (the operator's fix depends on it)")
	}

	// The exact two-step flow the error prescribes: the config regen drops the
	// host (the flag now reads true), and the re-run flip proceeds.
	if err := os.WriteFile(conf, []byte("dbs: []\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	confirmPublicReady = func(string, string) {}
	rt, _ = reg.Get(host)
	if err := hibernateOn(reg, rt, "lchat@", "lchat-bot@", "lchat-router"); err != nil {
		t.Fatalf("re-run flip after exclusion: %v", err)
	}
	if len(calls) == 0 || calls[0] != "disable --now lchat@"+host {
		t.Fatalf("re-run flip sequence = %v", calls)
	}
}

// The litestream guard's two-step leaves flag-set-but-unit-running behind; the
// promised re-run must FINISH the handover, not early-exit on the flag (hit
// live on the first bulk flip: "already hibernating" with the unit still up).
func TestHibernateOnRerunFinishesHandover(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "flip-rerun.example.com"
	if _, err := addInstance(reg, addInstanceOpts{Host: host}); err != nil {
		t.Fatal(err)
	}
	if err := reg.SetHibernate(host, true); err != nil { // the guard's leftover state
		t.Fatal(err)
	}
	oldQ := systemctlQuery
	systemctlQuery = func(args ...string) error { return nil } // unit reads active
	defer func() { systemctlQuery = oldQ }()
	var calls []string
	systemctl = func(args ...string) error { calls = append(calls, strings.Join(args, " ")); return nil }
	confirmPublicReady = func(string, string) { calls = append(calls, "confirm") }

	rt, _ := reg.Get(host)
	if err := hibernateOn(reg, rt, "lchat@", "lchat-bot@", "lchat-router"); err != nil {
		t.Fatalf("re-run: %v", err)
	}
	if len(calls) == 0 || calls[0] != "disable --now lchat@"+host {
		t.Fatalf("re-run must stop the unit first, got %v", calls)
	}
}

func TestCanResetGatesOnTheCanaryFlag(t *testing.T) {
	// The whole safety model: reset refuses anything not flagged a throwaway.
	if err := canReset(nil); err == nil {
		t.Error("canReset(nil) should refuse an unknown host")
	}
	if err := canReset(&registry.Route{Host: "push.example.com", Kind: "service", Canary: true}); err == nil {
		t.Error("canReset should refuse a non-instance route even if flagged")
	}
	real := &registry.Route{Host: "family.example.com", Kind: "instance", Canary: false}
	if err := canReset(real); err == nil {
		t.Fatal("canReset MUST refuse a real (unflagged) instance — this is the data-safety gate")
	}
	canary := &registry.Route{Host: "test-x.11ch.at", Kind: "instance", Canary: true}
	if err := canReset(canary); err != nil {
		t.Fatalf("canReset should allow a flagged canary instance, got: %v", err)
	}
}

func TestArchiveInstanceDBMovesDBKeepsEnv(t *testing.T) {
	dir := t.TempDir()
	oldData := instanceDataDir
	instanceDataDir = dir
	defer func() { instanceDataDir = oldData }()

	host := "test-x.11ch.at"
	// Seed the DB set + a blob dir + the env/vapid that must SURVIVE.
	for _, f := range []string{host + ".db", host + ".db-wal", host + ".db-shm", host + ".env", host + ".vapid"} {
		if err := os.WriteFile(filepath.Join(dir, f), []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.MkdirAll(filepath.Join(dir, host+"-blobs"), 0o700); err != nil {
		t.Fatal(err)
	}

	if err := archiveInstanceDB(host); err != nil {
		t.Fatalf("archiveInstanceDB: %v", err)
	}

	// DB + blobs gone from /data; env + vapid kept in place.
	for _, gone := range []string{host + ".db", host + ".db-wal", host + ".db-shm", host + "-blobs"} {
		if _, err := os.Stat(filepath.Join(dir, gone)); !os.IsNotExist(err) {
			t.Errorf("%s should have been archived out of the data dir", gone)
		}
	}
	for _, kept := range []string{host + ".env", host + ".vapid"} {
		if _, err := os.Stat(filepath.Join(dir, kept)); err != nil {
			t.Errorf("%s must survive a reset (admin token + config): %v", kept, err)
		}
	}
	// And the DB is recoverable under /data/trash, not destroyed.
	trashes, _ := filepath.Glob(filepath.Join(dir, "trash", host+"-reset-*", host+".db"))
	if len(trashes) != 1 {
		t.Errorf("archived DB should be recoverable in /data/trash, found %d", len(trashes))
	}
}

func TestSanitizeGroupName(t *testing.T) {
	long := strings.Repeat("é", 40) // 80 bytes — the cap must cut on a rune boundary
	cases := []struct{ in, want string }{
		{"  The Campbells  ", "The Campbells"},
		{"Line\nBREAK=1\ninjection", "LineBREAK=1injection"}, // env-line injection defused
		{"tabs\tand\rreturns", "tabsandreturns"},
		{long, strings.Repeat("é", 30)},
		{"\n\t ", ""},
	}
	for _, c := range cases {
		if got := sanitizeGroupName(c.in); got != c.want {
			t.Errorf("sanitizeGroupName(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

// A seeded display name lands in the instance env (LCHAT_GROUP_NAME) already
// sanitized — the instance names itself from it at first boot.
func TestAddInstanceSeedsGroupName(t *testing.T) {
	reg := controlTestEnv(t)
	host := "named.example.com"
	if _, err := addInstance(reg, addInstanceOpts{Host: host, GroupName: " The Campbells\n "}); err != nil {
		t.Fatalf("addInstance: %v", err)
	}
	env, err := readEnvFile(filepath.Join(instanceDataDir, host+".env"))
	if err != nil {
		t.Fatalf("read env: %v", err)
	}
	if env["LCHAT_GROUP_NAME"] != "The Campbells" {
		t.Errorf("LCHAT_GROUP_NAME = %q, want %q", env["LCHAT_GROUP_NAME"], "The Campbells")
	}

	// No name → no env line at all (the instance keeps its default behaviour).
	host2 := "unnamed.example.com"
	if _, err := addInstance(reg, addInstanceOpts{Host: host2}); err != nil {
		t.Fatalf("addInstance: %v", err)
	}
	env2, err := readEnvFile(filepath.Join(instanceDataDir, host2+".env"))
	if err != nil {
		t.Fatalf("read env: %v", err)
	}
	if _, present := env2["LCHAT_GROUP_NAME"]; present {
		t.Error("empty group name still wrote LCHAT_GROUP_NAME")
	}
}

// applySeededName consumes LCHAT_GROUP_NAME exactly once: it names a fresh
// space and never overrides a name an admin has since chosen.
func TestApplySeededName(t *testing.T) {
	db := newTestDB(t)
	t.Setenv("LCHAT_GROUP_NAME", "Book Club")
	if err := applySeededName(db); err != nil {
		t.Fatal(err)
	}
	if got := db.getGroupName(); got != "Book Club" {
		t.Errorf("seeded name = %q, want Book Club", got)
	}
	// A later boot with a different env value must not clobber the set name.
	t.Setenv("LCHAT_GROUP_NAME", "Usurper")
	if err := applySeededName(db); err != nil {
		t.Fatal(err)
	}
	if got := db.getGroupName(); got != "Book Club" {
		t.Errorf("after re-seed, name = %q, want Book Club (seed-only)", got)
	}
}

// The readiness probe's status vocabulary: an instance's own answers (2xx-4xx
// bar 404) mean ready; 404 is the router's "unknown host" (a route still
// replicating to its owner box) and must keep the probe waiting, like any 5xx.
func TestPublicReadyStatus(t *testing.T) {
	for code, want := range map[int]bool{200: true, 302: true, 401: true, 404: false, 500: false, 502: false} {
		if got := publicReadyStatus(code); got != want {
			t.Errorf("publicReadyStatus(%d) = %v, want %v", code, got, want)
		}
	}
}

// A hibernating instance the mesh placed on a peer box never listens on the
// local socket — the setup link then mints through the public path (the same
// router hop members use, which follows the mesh to wherever the instance
// woke). Both paths failing surfaces both errors and no link.
func TestAddInstanceSetupLinkPublicFallback(t *testing.T) {
	reg := controlTestEnv(t)
	systemctl = func(args ...string) error { return nil }
	oldMint := mintPublicSetupInvite
	defer func() { mintPublicSetupInvite = oldMint }()
	confirmPublicReady = func(string, string) { /* woke on the peer — nothing local */ }
	var mintedHost, mintedToken string
	mintPublicSetupInvite = func(host, token string) (string, error) {
		mintedHost, mintedToken = host, token
		return "https://" + host + "/join/setup#PUB", nil
	}

	res, err := addInstance(reg, addInstanceOpts{Host: "peerowned.example.com", Hibernate: true})
	if err != nil {
		t.Fatalf("addInstance: %v", err)
	}
	if res.SetupErr != nil || res.SetupLink != "https://peerowned.example.com/join/setup#PUB" {
		t.Fatalf("setup link = %q (err %v), want the public-path mint", res.SetupLink, res.SetupErr)
	}
	if mintedHost != "peerowned.example.com" || mintedToken != res.AdminToken {
		t.Errorf("public mint saw host %q, token match %v", mintedHost, mintedToken == res.AdminToken)
	}

	mintPublicSetupInvite = func(string, string) (string, error) { return "", fmt.Errorf("no route") }
	res2, err := addInstance(reg, addInstanceOpts{Host: "dark.example.com", Hibernate: true})
	if err != nil {
		t.Fatalf("addInstance: %v", err)
	}
	if res2.SetupLink != "" || res2.SetupErr == nil {
		t.Fatalf("double failure: link %q, err %v — want no link + a surfaced error", res2.SetupLink, res2.SetupErr)
	}
	if !strings.Contains(res2.SetupErr.Error(), "public") {
		t.Errorf("error should name both paths: %v", res2.SetupErr)
	}
}

// readopt (the undo for a Carloku fleet move) puts a removed space back
// LOSSLESSLY: every key of its kept env survives — add-instance would
// rewrite the file and drop the push-relay token and any `lchat env set`
// key — its live build is kept, and no setup invite is minted.
func TestAddInstanceReadoptKeepsTheEnvAndBuild(t *testing.T) {
	reg := controlTestEnv(t)
	const host = "kept.example.com"
	var calls []string
	systemctl = func(args ...string) error {
		calls = append(calls, strings.Join(args, " "))
		return nil
	}
	confirmPublicReady = func(h, _ string) { calls = append(calls, "confirm "+h) }

	// What `lchat remove` leaves behind: the env file and the live link.
	kept := map[string]string{
		"LCHAT_ADMIN_TOKEN":      "kept-admin-token",
		"LCHAT_PUSH_RELAY_URL":   "https://push.example.com",
		"LCHAT_PUSH_RELAY_TOKEN": "kept-relay-token",
		"LCHAT_FETCH_URL":        "https://fetch.example.com",
	}
	if err := writeEnvFile(filepath.Join(instanceDataDir, host+".env"), kept); err != nil {
		t.Fatal(err)
	}
	src := filepath.Join(t.TempDir(), "old")
	writeFakeBinary(t, src, "old-binary")
	if err := stageVersion(src, "old1111"); err != nil {
		t.Fatal(err)
	}
	if err := pointLive(host, "old1111"); err != nil {
		t.Fatal(err)
	}

	res, err := addInstance(reg, addInstanceOpts{Host: host, AdminToken: "kept-admin-token", Hibernate: true, Readopt: true})
	if err != nil {
		t.Fatalf("readopt: %v", err)
	}
	if res.SetupLink != "" || res.SetupErr != nil {
		t.Errorf("readopt minted a setup link: %q, %v", res.SetupLink, res.SetupErr)
	}
	got, err := readEnvFile(filepath.Join(instanceDataDir, host+".env"))
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range kept {
		if got[k] != v {
			t.Errorf("env %s = %q after readopt, want the kept %q", k, got[k], v)
		}
	}
	rt, err := reg.Get(host)
	if err != nil || rt == nil || rt.Status != "ready" || !rt.Hibernate {
		t.Fatalf("route = %+v, %v; want a ready hibernating route", rt, err)
	}
	if v, _ := liveVersion(host); v != "old1111" || rt.Version != "old1111" {
		t.Errorf("live = %q, route version = %q; want the kept old1111", v, rt.Version)
	}
}
