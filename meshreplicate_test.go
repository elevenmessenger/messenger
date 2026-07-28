package main

// Tests for meshreplicate.go: the trust boundary in toLocalRoute (only
// content fields survive a peer's payload; Socket/DBPath are always derived
// locally), the receiving handler's bearer auth, and the full round trip over
// a plain HTTP peer (meshReplicateRoute's TLS-SNI-pinned dial for https peers
// mirrors mesh.go's own newPeerProxy, already exercised by TestPeerProxyRewrite
// — this file proves the request/response/auth/upsert plumbing, not the TLS
// mechanics a second time).

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

// toLocalRoute must never trust a peer's Socket/DBPath (box-local filesystem
// layout) — it derives both itself from Host, exactly like registerInstance
// does for a route created locally.
func TestMeshRoutePayloadTrustBoundary(t *testing.T) {
	route := Route{
		Host: "space1.11ch.at", Kind: "instance", Socket: "/peer/only/space1.sock",
		DBPath: "/peer/only/space1.db", Hibernate: true, Version: "v1",
		AppStoreURL: "https://apps.example.com", HomeRegion: "eu",
		Replication: replicationDaily,
	}
	payload := routeToPayload(route)

	// Round-trip through JSON, as it travels over the wire.
	body, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	var decoded meshRoutePayload
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}

	local, err := decoded.toLocalRoute()
	if err != nil {
		t.Fatalf("toLocalRoute: %v", err)
	}
	if local.Socket == route.Socket || local.DBPath == route.DBPath {
		t.Fatalf("peer's Socket/DBPath leaked through: got %q / %q", local.Socket, local.DBPath)
	}
	if want := filepath.Join(instanceSocketDir, "space1.11ch.at.sock"); local.Socket != want {
		t.Fatalf("Socket = %q, want locally-derived %q", local.Socket, want)
	}
	if want := filepath.Join(instanceDataDir, "space1.11ch.at.db"); local.DBPath != want {
		t.Fatalf("DBPath = %q, want locally-derived %q", local.DBPath, want)
	}
	if local.Host != route.Host || local.Version != route.Version || local.AppStoreURL != route.AppStoreURL || local.HomeRegion != route.HomeRegion || !local.Hibernate {
		t.Fatalf("content fields did not survive: %+v", local)
	}
	// The replication class rides the mesh too — a space that fails over to a
	// peer box must keep its durability rung, not silently revert to stream
	// (safe for the data, wrong for the plan's economics).
	if local.Replication != replicationDaily {
		t.Fatalf("replication class did not survive: %q, want %q", local.Replication, replicationDaily)
	}
	if local.Status != "" || local.NextDue != 0 || local.CreatedAt != 0 {
		t.Fatalf("receiver-local lifecycle fields should be zero, got %+v", local)
	}
}

// An invalid host in the payload must be rejected, not silently coerced into
// a filename/socket path.
func TestMeshRoutePayloadRejectsBadHost(t *testing.T) {
	if _, err := (meshRoutePayload{Host: "not a host!!"}).toLocalRoute(); err == nil {
		t.Fatal("bad host should be rejected")
	}
}

// meshRouteHandler: wrong or missing bearer is 401 and never touches the
// registry; a correctly authenticated request upserts the route and reloads
// the router so it's immediately servable.
func TestMeshRouteHandlerAuth(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	rt, err := newRouter(reg, nil)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	srv := httptest.NewServer(meshRouteHandler(reg, rt, "correct-token"))
	defer srv.Close()

	route := Route{Host: "space2.11ch.at", Kind: "instance", Hibernate: true}
	body, _ := json.Marshal(routeToPayload(route))

	post := func(bearer string) int {
		req, _ := http.NewRequest(http.MethodPost, srv.URL, bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("post: %v", err)
		}
		defer resp.Body.Close()
		return resp.StatusCode
	}

	if code := post(""); code != http.StatusUnauthorized {
		t.Fatalf("no bearer: got %d, want 401", code)
	}
	if code := post("wrong-token"); code != http.StatusUnauthorized {
		t.Fatalf("wrong bearer: got %d, want 401", code)
	}
	if rt.allowed(route.Host) {
		t.Fatal("route must not exist after unauthorized attempts")
	}

	if code := post("correct-token"); code != http.StatusNoContent {
		t.Fatalf("correct bearer: got %d, want 204", code)
	}
	if !rt.allowed(route.Host) {
		t.Fatal("route should be servable immediately after a successful replication (reload)")
	}
}

// The full round trip over a plain HTTP peer: meshReplicateRoute dials the
// peer's raw address and the handler on the other end upserts + reloads.
func TestMeshReplicateRouteOverHTTP(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	rt, err := newRouter(reg, nil)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	mux := http.NewServeMux()
	mux.Handle("POST /api/mesh/route", meshRouteHandler(reg, rt, "shared-secret"))
	srv := httptest.NewServer(mux)
	defer srv.Close()

	route := testRoute("space3.11ch.at")
	if err := meshReplicateRoute(context.Background(), srv.URL, "shared-secret", routeToPayload(route)); err != nil {
		t.Fatalf("meshReplicateRoute: %v", err)
	}
	if !rt.allowed(route.Host) {
		t.Fatal("route was not replicated")
	}

	if err := meshReplicateRoute(context.Background(), srv.URL, "wrong-secret", routeToPayload(route)); err == nil {
		t.Fatal("wrong token should be rejected")
	}
}

// The instance env rides replication: the receiving box writes /data/<host>.env
// from the payload, so its first wake of the host boots with the SAME admin
// token the creating box minted — without it, the creator's setup link could
// never authenticate against a peer-woken instance. A payload without a token
// (an older peer) must never clobber an env that already exists.
func TestMeshReplicationCarriesInstanceEnv(t *testing.T) {
	dir := t.TempDir()
	oldData := instanceDataDir
	instanceDataDir = dir
	defer func() { instanceDataDir = oldData }()

	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	rt, err := newRouter(reg, nil)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	mux := http.NewServeMux()
	mux.Handle("POST /api/mesh/route", meshRouteHandler(reg, rt, "shared-secret"))
	srv := httptest.NewServer(mux)
	defer srv.Close()

	route := testRoute("space4.11ch.at")
	route.PushRelayURL = "https://push.example.com"
	env := map[string]string{
		"LCHAT_ADMIN_TOKEN": "tok-abc",
		"LCHAT_ENTITLEMENT": "paid",
		"LCHAT_GROUP_NAME":  "The Campbells",
	}
	if err := meshReplicateRoute(context.Background(), srv.URL, "shared-secret", payloadFromRouteEnv(route, env)); err != nil {
		t.Fatalf("meshReplicateRoute: %v", err)
	}
	got, err := readEnvFile(filepath.Join(dir, route.Host+".env"))
	if err != nil {
		t.Fatalf("receiver wrote no env file: %v", err)
	}
	if got["LCHAT_ADMIN_TOKEN"] != "tok-abc" || got["LCHAT_ENTITLEMENT"] != "paid" || got["LCHAT_GROUP_NAME"] != "The Campbells" {
		t.Errorf("replicated env = %v", got)
	}
	// Route fields that are ALSO env values must land through the shared
	// builder, exactly as materializeInstance writes them locally.
	if got["LCHAT_PUSH_RELAY_URL"] != "https://push.example.com" {
		t.Errorf("push relay url = %q, want the route's", got["LCHAT_PUSH_RELAY_URL"])
	}

	// A token-less payload (older peer, or a host with no env at the source)
	// upserts the route but leaves the existing env alone.
	if err := meshReplicateRoute(context.Background(), srv.URL, "shared-secret", routeToPayload(route)); err != nil {
		t.Fatalf("re-replicate: %v", err)
	}
	if got, _ := readEnvFile(filepath.Join(dir, route.Host+".env")); got["LCHAT_ADMIN_TOKEN"] != "tok-abc" {
		t.Errorf("token-less payload clobbered the env: %v", got)
	}
}

// The tombstone: a valid DELETE removes the row, the instance's in.<host>
// row, and the REPLICATED env file (a destroyed space's admin token is not
// ours to keep) — idempotently, so re-sends and prune sweeps never error.
// Auth gates it like every mesh endpoint.
func TestMeshRouteDeleteHandler(t *testing.T) {
	dir := t.TempDir()
	oldData := instanceDataDir
	instanceDataDir = dir
	defer func() { instanceDataDir = oldData }()

	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	rt, err := newRouter(reg, nil)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	mux := http.NewServeMux()
	mux.Handle("POST /api/mesh/route", meshRouteHandler(reg, rt, "shared-secret"))
	mux.Handle("DELETE /api/mesh/route/{host}", meshRouteDeleteHandler(reg, rt, "shared-secret"))
	srv := httptest.NewServer(mux)
	defer srv.Close()

	// Replicate a route (with env) + a webhook-ingest row for it.
	route := testRoute("gone.11ch.at")
	env := map[string]string{"LCHAT_ADMIN_TOKEN": "tok-dead"}
	if err := meshReplicateRoute(context.Background(), srv.URL, "shared-secret", payloadFromRouteEnv(route, env)); err != nil {
		t.Fatalf("replicate: %v", err)
	}
	if err := reg.upsert(Route{Host: "in.gone.11ch.at", Kind: "hooks", Socket: "/run/lchat/hooks.sock"}); err != nil {
		t.Fatal(err)
	}

	// Wrong bearer never deletes.
	if err := meshDeleteRoute(context.Background(), srv.URL, "wrong-secret", route.Host); err == nil {
		t.Fatal("wrong token should be rejected")
	}
	if !rt.allowed(route.Host) {
		t.Fatal("unauthorized tombstone deleted the route")
	}

	if err := meshDeleteRoute(context.Background(), srv.URL, "shared-secret", route.Host); err != nil {
		t.Fatalf("tombstone: %v", err)
	}
	if rt.allowed(route.Host) {
		t.Error("route survived its tombstone")
	}
	if got, _ := reg.get("in." + route.Host); got != nil {
		t.Error("webhook-ingest row survived the tombstone")
	}
	if _, err := os.Stat(filepath.Join(dir, route.Host+".env")); !os.IsNotExist(err) {
		t.Error("replicated env file survived the tombstone")
	}
	// Idempotent: tombstoning an absent host answers success.
	if err := meshDeleteRoute(context.Background(), srv.URL, "shared-secret", route.Host); err != nil {
		t.Errorf("re-tombstone of an absent host: %v", err)
	}
}

// The reconciliation listing exposes only in-scope hibernating instance hosts.
func TestMeshRouteListHandler(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	rt, err := newRouter(reg, nil)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	seed := func(host, kind string, hib bool) {
		t.Helper()
		if err := reg.upsert(Route{Host: host, Kind: kind, Socket: "/run/lchat/" + host + ".sock", Hibernate: hib}); err != nil {
			t.Fatal(err)
		}
	}
	seed("a.11ch.at", "instance", true)     // in
	seed("b.11ch.at", "instance", false)    // out: not hibernating
	seed("c.example.com", "instance", true) // out: out of scope
	seed("d.11ch.at", "service", true)      // out: not an instance
	srv := httptest.NewServer(meshRouteListHandler(reg, rt, "shared-secret", []string{"11ch.at"}))
	defer srv.Close()

	hosts, err := meshListRoutes(context.Background(), srv.URL, "shared-secret", "a.11ch.at")
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	if len(hosts) != 1 || hosts[0] != "a.11ch.at" {
		t.Errorf("hosts = %v, want [a.11ch.at]", hosts)
	}
	if _, err := meshListRoutes(context.Background(), srv.URL, "wrong-secret", "a.11ch.at"); err == nil {
		t.Error("wrong token should be rejected")
	}
}

// pruneCandidates: only in-scope peer hosts the source knows nothing about —
// and NOTHING when the source's own in-scope view is empty (the guard that
// keeps a misread registry from mass-deleting a peer).
func TestPruneCandidates(t *testing.T) {
	source := []string{"alive.11ch.at", "flipped.11ch.at"}
	peer := []string{"alive.11ch.at", "flipped.11ch.at", "dead.11ch.at", "other.example.com"}
	domains := []string{"11ch.at"}

	got := pruneCandidates(source, peer, domains, 2)
	if len(got) != 1 || got[0] != "dead.11ch.at" {
		t.Errorf("candidates = %v, want [dead.11ch.at]", got)
	}
	if got := pruneCandidates(nil, peer, domains, 0); got != nil {
		t.Errorf("zero-guard failed: %v", got)
	}
}
