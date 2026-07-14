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
	if err := meshReplicateRoute(context.Background(), srv.URL, "shared-secret", route); err != nil {
		t.Fatalf("meshReplicateRoute: %v", err)
	}
	if !rt.allowed(route.Host) {
		t.Fatal("route was not replicated")
	}

	if err := meshReplicateRoute(context.Background(), srv.URL, "wrong-secret", route); err == nil {
		t.Fatal("wrong token should be rejected")
	}
}
