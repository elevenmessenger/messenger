package main

// Route replication across the activator mesh (mesh.go). registerInstance's
// reg.upsert only ever writes ONE box's registry — but a host under
// LCHAT_MESH_DOMAINS needs a routes row on every live mesh member before HRW
// can honestly place it there (mesh.go's inScope doc comment: a box with no
// row for a host 404s it, never wakes it). This file is the fan-out:
//
//   - An admin RPC, POST /api/mesh/route (meshRouteHandler, wired by runRouter
//     only when the mesh is on), inserts or updates one route.
//   - registerInstance calls fanOutMeshRoute right after its local upsert,
//     best-effort against whichever peers are live right now.
//   - `lchat mesh-seed <peer>` (runMeshSeed) bulk-replicates every existing
//     in-scope route once — the catch-up a freshly joined box needs before it
//     can serve anything, since it joins with an empty registry.
//
// Both paths send only the fields a route's CONTENT actually needs (host,
// kind, hibernate flag, per-instance config) — never Socket/DBPath, which are
// box-local filesystem layout the receiving box must derive itself exactly as
// registerInstance does for a route created locally, and never
// Status/NextDue/CreatedAt, which are receiver-local lifecycle state.
//
// Honest gap: route MUTATIONS after creation (rename, remove, a hibernate
// flip) are not replicated — only the initial registerInstance fan-out and
// the one-time seed. A box whose peer never saw a later change either serves
// stale config (rare per-instance fields) or, for a removed host, still has a
// row an out-of-scope hash never assigns it anyway (mesh.go's inScope). Worth
// closing before mesh placement is load-bearing for more than the initial
// auto-provisioned space pool.

import (
	"bytes"
	"context"
	"crypto/subtle"
	"crypto/tls"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// meshRoutePayload is the wire shape for one replicated route — deliberately
// narrower than Route (see file doc comment). The Env* fields carry the
// per-instance EnvironmentFile values that are NOT route fields (admin token,
// entitlement, seeded name): a hibernating route's first wake on the receiving
// box reads /data/<host>.env exactly as a local wake would (activator.go
// s3Backend.start), so without them a peer-woken instance would boot with no
// admin token and the creating box's setup link could never authenticate.
// They ride the same verified-TLS, mesh-token-authenticated hop the
// PushRelayToken already does.
type meshRoutePayload struct {
	Host           string
	Kind           string
	Hibernate      bool
	Replication    string
	AppStoreURL    string
	HomeOrigin     string
	PushRelayURL   string
	PushRelayToken string
	HomeRegion     string
	Provider       string
	Version        string
	EnvAdminToken  string
	EnvEntitlement string
	EnvGroupName   string
}

func routeToPayload(r Route) meshRoutePayload {
	return meshRoutePayload{
		Host: r.Host, Kind: r.Kind, Hibernate: r.Hibernate, Replication: r.Replication,
		AppStoreURL: r.AppStoreURL, HomeOrigin: r.HomeOrigin,
		PushRelayURL: r.PushRelayURL, PushRelayToken: r.PushRelayToken,
		HomeRegion: r.HomeRegion, Provider: r.Provider, Version: r.Version,
	}
}

// payloadFromRouteEnv is routeToPayload plus the instance env values the
// receiving box must reproduce (see the meshRoutePayload doc). env is the
// same map materializeInstance writes to /data/<host>.env (or a readEnvFile
// of it, for the seed).
func payloadFromRouteEnv(r Route, env map[string]string) meshRoutePayload {
	p := routeToPayload(r)
	p.EnvAdminToken = env["LCHAT_ADMIN_TOKEN"]
	p.EnvEntitlement = env["LCHAT_ENTITLEMENT"]
	p.EnvGroupName = env["LCHAT_GROUP_NAME"]
	return p
}

// toLocalRoute rebuilds a full Route from a peer's payload, deriving the
// box-local Socket/DBPath itself — never trusting a peer's filesystem layout
// — exactly as registerInstance does for a route created locally.
func (p meshRoutePayload) toLocalRoute() (Route, error) {
	host := strings.ToLower(strings.TrimSpace(p.Host))
	if !validHost(host) {
		return Route{}, fmt.Errorf("%w: %q", errInvalidHost, host)
	}
	socket := filepath.Join(instanceSocketDir, host+".sock")
	if err := checkSocketLen(socket); err != nil {
		return Route{}, err
	}
	return Route{
		Host: host, Kind: p.Kind, Socket: socket,
		DBPath:         filepath.Join(instanceDataDir, host+".db"),
		AppStoreURL:    p.AppStoreURL,
		HomeOrigin:     p.HomeOrigin,
		PushRelayURL:   p.PushRelayURL,
		PushRelayToken: p.PushRelayToken,
		HomeRegion:     p.HomeRegion,
		Provider:       p.Provider,
		Hibernate:      p.Hibernate,
		Replication:    p.Replication,
		Version:        p.Version,
	}, nil
}

// meshReplicateRoute POSTs one route to peer's /api/mesh/route, authenticated
// with the mesh's shared token. Used both by fanOutMeshRoute and by
// runMeshSeed's bulk seed.
// The peer's own base URL (LCHAT_MESH_SELF, typically a bare address like
// https://10.0.0.5) was never issued a certificate of its own — only
// registered, wildcard-covered instance hostnames get one. So — exactly like
// mesh.go's own newPeerProxy authenticates a proxied hop by the INSTANCE
// hostname, never the peer's bare identity — this dials the peer's raw
// address but performs TLS (and sends Host) as route.Host: a wildcard-covered
// hostname the receiving box's wildcard manager hands back a valid cert for
// regardless of whether that host is registered THERE yet (the "unknown
// subdomain still completes TLS" property wildcard.go relies on). Callers
// only ever pass an in-scope route (fanOutMeshRoute/runMeshSeed both check
// first), so this is never asked to authenticate as an out-of-scope host.
func meshReplicateRoute(ctx context.Context, peer, token string, payload meshRoutePayload) error {
	peerURL, err := url.Parse(peer)
	if err != nil || peerURL.Host == "" {
		return fmt.Errorf("bad peer URL %q: %w", peer, err)
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	reqURL := url.URL{Scheme: peerURL.Scheme, Host: payload.Host, Path: "/api/mesh/route"}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, reqURL.String(), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+token)

	dialAddr := peerDialAddr(peerURL)
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, network, dialAddr)
		},
	}
	if peerURL.Scheme == "https" {
		transport.DialTLSContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
			conn, err := (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, network, dialAddr)
			if err != nil {
				return nil, err
			}
			tlsConn := tls.Client(conn, &tls.Config{ServerName: payload.Host})
			if err := tlsConn.HandshakeContext(ctx); err != nil {
				conn.Close()
				return nil, err
			}
			return tlsConn, nil
		}
	}
	client := &http.Client{Transport: transport}

	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusNoContent {
		return fmt.Errorf("peer %s: %s", peer, resp.Status)
	}
	return nil
}

// fanOutMeshRoute replicates route to every OTHER live mesh member,
// best-effort: a peer that's down or errors just can't yet serve this host
// (see the file doc comment's honest gap on mutations — creation retries only
// via a later add-instance or an operator's mesh-seed rerun). A no-op — byte-
// identical to today — whenever the mesh is off or the host is out of
// LCHAT_MESH_DOMAINS scope, so self-hosters and non-mesh boxes are untouched.
// Called right after registerInstance's local reg.upsert.
func fanOutMeshRoute(hc *hibernateConfig, route Route, env map[string]string) {
	mesh, err := meshFromEnv(hc)
	if err != nil || mesh == nil || !mesh.inScope(route.Host) {
		return
	}
	payload := payloadFromRouteEnv(route, env)
	mesh.beat() // one synchronous PUT+LIST for a fresh membership view
	for _, peer := range mesh.liveBoxes() {
		if peer == mesh.self {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		err := meshReplicateRoute(ctx, peer, mesh.token, payload)
		cancel()
		if err != nil {
			log.Printf("mesh: replicate %s to %s failed: %v — it can't serve this host until a later replication succeeds", route.Host, peer, err)
		} else {
			log.Printf("mesh: replicated %s to %s", route.Host, peer)
		}
	}
}

// meshRouteHandler is the receiving side: POST /api/mesh/route, wired by
// runRouter only when the mesh is on. Bearer-authenticated with the same
// shared token every mesh member is configured with — without this, any
// caller could hand this box arbitrary routes.
func meshRouteHandler(reg *Registry, rt *router, token string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		const prefix = "Bearer "
		auth := r.Header.Get("Authorization")
		if !strings.HasPrefix(auth, prefix) ||
			subtle.ConstantTimeCompare([]byte(strings.TrimPrefix(auth, prefix)), []byte(token)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		var payload meshRoutePayload
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&payload); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		route, err := payload.toLocalRoute()
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if err := reg.upsert(route); err != nil {
			log.Printf("mesh: route replication upsert %s failed: %v", route.Host, err)
			http.Error(w, "internal error", http.StatusInternalServerError)
			return
		}
		// The instance env travels with the route (meshRoutePayload doc): a
		// peer-woken instance must boot with the SAME admin token its creator
		// minted, or the setup link dies and the admin console is orphaned.
		// The sender is canonical, so a re-replication may overwrite — but a
		// payload WITHOUT a token (an older peer) never clobbers a file that
		// exists.
		if payload.EnvAdminToken != "" {
			env := instanceEnvMap(payload.EnvAdminToken, payload.AppStoreURL, payload.HomeOrigin,
				payload.PushRelayURL, payload.PushRelayToken, payload.EnvEntitlement, payload.EnvGroupName)
			if err := writeEnvFile(filepath.Join(instanceDataDir, route.Host+".env"), env); err != nil {
				log.Printf("mesh: route replication env write %s failed: %v — its first wake here will boot token-less", route.Host, err)
			}
		}
		if err := rt.reload(); err != nil {
			log.Printf("mesh: route replication reload after %s failed: %v", route.Host, err)
		}
		w.WriteHeader(http.StatusNoContent)
	}
}

// runMeshSeed is `lchat mesh-seed <peer-base-url>`: bulk-replicates every
// existing in-scope, hibernating route to one peer — the one-time catch-up a
// freshly joined box needs (it starts with an empty registry) before HRW can
// honestly place any host there. Reads LCHAT_MESH_DOMAINS/LCHAT_MESH_TOKEN
// directly rather than through meshFromEnv: the CALLER (the already-running
// box doing the seeding) need not have LCHAT_MESH_SELF set yet — seeding is
// an operator step that runs before the mesh itself is flipped on (see
// docs/instance-router.md).
func runMeshSeed(args []string) {
	fs := flag.NewFlagSet("mesh-seed", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	envFile := fs.String("env-file", "", "load LCHAT_MESH_* (and anything else) from this KEY=value file first — lets a sudo'd operator run borrow the router's env (e.g. /data/router.env) without a root shell")
	_ = fs.Parse(reorderFlagsFirst(fs, args))
	if *envFile != "" {
		kv, err := readEnvFile(*envFile)
		if err != nil {
			die("mesh-seed: read --env-file: %v", err)
		}
		for k, v := range kv {
			if os.Getenv(k) == "" { // real env always wins over the file
				os.Setenv(k, v)
			}
		}
	}
	peer := fs.Arg(0)
	if peer == "" {
		die("mesh-seed: usage: lchat mesh-seed [--env-file /data/router.env] <peer-base-url>")
	}
	domains := splitDomains(os.Getenv("LCHAT_MESH_DOMAINS"))
	if len(domains) == 0 {
		die("mesh-seed: LCHAT_MESH_DOMAINS must be set to the domains this seed covers")
	}
	token := strings.TrimSpace(os.Getenv("LCHAT_MESH_TOKEN"))
	if token == "" {
		die("mesh-seed: LCHAT_MESH_TOKEN must be set")
	}

	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("mesh-seed: open registry: %v", err)
	}
	routes, err := reg.list()
	if err != nil {
		die("mesh-seed: list routes: %v", err)
	}
	seeded := 0
	for _, route := range routes {
		if !route.Hibernate || !hostInDomains(route.Host, domains) {
			continue
		}
		// The instance env rides along (meshRoutePayload doc) — without it the
		// peer wakes this host token-less. Missing file (never materialized
		// here either) just seeds the bare route, exactly as before.
		env, envErr := readEnvFile(filepath.Join(instanceDataDir, route.Host+".env"))
		if envErr != nil && !os.IsNotExist(envErr) {
			fmt.Printf("  %s: env unreadable (%v) — seeding the bare route\n", route.Host, envErr)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		err := meshReplicateRoute(ctx, peer, token, payloadFromRouteEnv(route, env))
		cancel()
		if err != nil {
			fmt.Printf("  %s: FAILED (%v)\n", route.Host, err)
			continue
		}
		fmt.Printf("  %s: seeded\n", route.Host)
		seeded++
	}
	fmt.Printf("seeded %d/%d in-scope hibernating route(s) to %s\n", seeded, len(routes), peer)
}
