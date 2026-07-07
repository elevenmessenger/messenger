package main

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// controlTestEnv redirects every path the creation core touches into temp dirs
// and replaces systemd with a fake that binds the instance's unix socket itself
// (serving the health check and the setup-invite mint), so addInstance runs its
// real state machine — env files, registry, symlinks, health checks — with no
// systemd and no /data.
func controlTestEnv(t *testing.T) *Registry {
	t.Helper()

	oldData, oldSock, oldOpt, oldSelf, oldSysctl, oldDisk, oldReady := instanceDataDir, instanceSocketDir, optDir, selfPath, systemctl, freeDiskBytes, confirmPublicReady
	t.Cleanup(func() {
		instanceDataDir, instanceSocketDir, optDir, selfPath, systemctl, freeDiskBytes, confirmPublicReady = oldData, oldSock, oldOpt, oldSelf, oldSysctl, oldDisk, oldReady
	})
	confirmPublicReady = func(string, string) {} // no router to dial in tests

	instanceDataDir = t.TempDir()
	optDir = t.TempDir()
	// The socket dir must stay under the ~104-byte sun_path limit, and t.TempDir
	// embeds the test name — use a plain short temp dir instead.
	sockDir, err := os.MkdirTemp("", "lcs")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(sockDir) })
	instanceSocketDir = sockDir

	// Stage a stub file, not the multi-MB test binary.
	stub := filepath.Join(t.TempDir(), "stub")
	if err := os.WriteFile(stub, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	selfPath = func() (string, error) { return stub, nil }

	freeDiskBytes = func(string) (uint64, error) { return 100 << 30, nil }

	// The systemd stand-in: "enable --now lchat@<host>" binds the instance socket
	// and answers like a healthy instance; everything else is a no-op.
	systemctl = func(args ...string) error {
		if len(args) == 3 && args[0] == "enable" && args[1] == "--now" && strings.HasPrefix(args[2], "lchat@") {
			host := strings.TrimPrefix(args[2], "lchat@")
			ln, err := net.Listen("unix", filepath.Join(instanceSocketDir, host+".sock"))
			if err != nil {
				return err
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
		return nil
	}

	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatal(err)
	}
	return reg
}

func newTestControld(t *testing.T, reg *Registry, maxInstances int) (*httptest.Server, string) {
	t.Helper()
	token := "test-control-token"
	c := &controld{reg: reg, tokenHash: hashToken(token), maxInstances: maxInstances, minFreeGB: 5}
	srv := httptest.NewServer(c.handler())
	t.Cleanup(srv.Close)
	return srv, token
}

func controlCreate(t *testing.T, srv *httptest.Server, token, host string) *http.Response {
	t.Helper()
	body, _ := json.Marshal(map[string]string{"host": host})
	req, _ := http.NewRequest("POST", srv.URL+"/instances", bytes.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	return resp
}

func decodeBody(t *testing.T, resp *http.Response) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&m); err != nil {
		t.Fatalf("decode body: %v", err)
	}
	return m
}

func TestControldRequiresToken(t *testing.T) {
	reg := controlTestEnv(t)
	srv, _ := newTestControld(t, reg, 40)

	if resp := controlCreate(t, srv, "", "a.example.com"); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("no token: status = %d, want 401", resp.StatusCode)
	}
	if resp := controlCreate(t, srv, "wrong", "a.example.com"); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("bad token: status = %d, want 401", resp.StatusCode)
	}
}

func TestControldCreatesInstance(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 40)

	resp := controlCreate(t, srv, token, "new.example.com")
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d, want 201", resp.StatusCode)
	}
	m := decodeBody(t, resp)
	if m["host"] != "new.example.com" || m["url"] != "https://new.example.com" {
		t.Errorf("host/url = %v/%v", m["host"], m["url"])
	}
	setup, _ := m["setup_link"].(string)
	if !strings.HasPrefix(setup, "https://new.example.com/join/setup#") {
		t.Errorf("setup_link = %q", setup)
	}
	admin, _ := m["admin_link"].(string)
	if !strings.HasPrefix(admin, "https://new.example.com/admin#token=") {
		t.Errorf("admin_link = %q", admin)
	}

	// The route is registered ready and the env file holds the same token.
	rt, err := reg.get("new.example.com")
	if err != nil || rt == nil || rt.Status != "ready" || rt.Kind != "instance" {
		t.Fatalf("route = %+v, err %v", rt, err)
	}
	env, err := readEnvFile(filepath.Join(instanceDataDir, "new.example.com.env"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(admin, env["LCHAT_ADMIN_TOKEN"]) {
		t.Error("admin_link token does not match the env file")
	}
}

func TestControldConfirmsPublicReady(t *testing.T) {
	reg := controlTestEnv(t)
	var confirmed string
	confirmPublicReady = func(host, addr string) { confirmed = host }
	srv, token := newTestControld(t, reg, 40)

	if resp := controlCreate(t, srv, token, "ready.example.com"); resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d, want 201", resp.StatusCode)
	}
	// Readiness through the public path is confirmed for the new host before the
	// setup link is returned, so a click lands on a ready admin sign-on.
	if confirmed != "ready.example.com" {
		t.Errorf("confirmPublicReady called with %q, want ready.example.com", confirmed)
	}
}

func TestControldAtCapacity(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 1)

	if err := reg.upsert(Route{Host: "full.example.com", Kind: "instance", Socket: "/x.sock", Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	resp := controlCreate(t, srv, token, "new.example.com")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", resp.StatusCode)
	}
	if m := decodeBody(t, resp); m["error"] != "at_capacity" {
		t.Errorf("error = %v, want at_capacity", m["error"])
	}
}

func TestControldServiceRoutesDontCountTowardCapacity(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 1)

	// A 'service' route (home, push, cloud) must not eat instance capacity.
	if err := reg.upsert(Route{Host: "home.example.com", Kind: "service", Socket: "/h.sock", Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	if resp := controlCreate(t, srv, token, "new.example.com"); resp.StatusCode != http.StatusCreated {
		t.Errorf("status = %d, want 201", resp.StatusCode)
	}
}

func TestControldDiskFloor(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 40)
	freeDiskBytes = func(string) (uint64, error) { return 1 << 30, nil } // 1 GB free, floor is 5

	resp := controlCreate(t, srv, token, "new.example.com")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", resp.StatusCode)
	}
	if m := decodeBody(t, resp); m["error"] != "at_capacity" {
		t.Errorf("error = %v, want at_capacity", m["error"])
	}
}

func TestControldHostExists(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 40)

	if err := reg.upsert(Route{Host: "taken.example.com", Kind: "instance", Socket: "/x.sock", Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	resp := controlCreate(t, srv, token, "taken.example.com")
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("status = %d, want 409", resp.StatusCode)
	}
	if m := decodeBody(t, resp); m["error"] != "host_exists" {
		t.Errorf("error = %v, want host_exists", m["error"])
	}
}

func TestControldInvalidHost(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 40)

	resp := controlCreate(t, srv, token, "Bad Host!")
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", resp.StatusCode)
	}
	if m := decodeBody(t, resp); m["error"] != "invalid_host" {
		t.Errorf("error = %v, want invalid_host", m["error"])
	}
}

func TestControldDeleteInstance(t *testing.T) {
	reg := controlTestEnv(t)
	srv, token := newTestControld(t, reg, 40)

	// Create a real (fake-systemd) instance first.
	if resp := controlCreate(t, srv, token, "gone.example.com"); resp.StatusCode != http.StatusCreated {
		t.Fatalf("create: %d", resp.StatusCode)
	}

	del := func(tok, host string) *http.Response {
		req, _ := http.NewRequest("DELETE", srv.URL+"/instances/"+host, nil)
		if tok != "" {
			req.Header.Set("Authorization", "Bearer "+tok)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { resp.Body.Close() })
		return resp
	}

	if r := del("", "gone.example.com"); r.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no token: %d, want 401", r.StatusCode)
	}
	if r := del(token, "never-was.example.com"); r.StatusCode != http.StatusNotFound {
		t.Fatalf("unknown host: %d, want 404", r.StatusCode)
	}
	if r := del(token, "gone.example.com"); r.StatusCode != http.StatusOK {
		t.Fatalf("delete: %d, want 200", r.StatusCode)
	}

	// The route is gone…
	if rt, _ := reg.get("gone.example.com"); rt != nil {
		t.Errorf("route still present after delete: %+v", rt)
	}
	// …the live data files are gone from /data…
	if _, err := os.Stat(filepath.Join(instanceDataDir, "gone.example.com.env")); !os.IsNotExist(err) {
		t.Error("env file still in /data — should be archived")
	}
	// …but ARCHIVED into the trash, not destroyed (the operator safety net).
	matches, err := filepath.Glob(filepath.Join(instanceDataDir, "trash", "gone.example.com-*", "gone.example.com.env"))
	if err != nil || len(matches) != 1 {
		t.Errorf("archived env not found in trash (matches=%v err=%v)", matches, err)
	}
}
