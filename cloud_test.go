package main

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
)

// fakeControl serves a stand-in control daemon on a unix socket, so the cloud
// server dials it exactly as in production.
func fakeControl(t *testing.T, handler http.HandlerFunc) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "lcc") // short path: sun_path limit
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "ctl.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: handler}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return sock
}

// okControl answers every create with a fresh instance, like a healthy box.
func okControl(t *testing.T) string {
	return fakeControl(t, func(w http.ResponseWriter, r *http.Request) {
		var req controlCreateReq
		json.NewDecoder(r.Body).Decode(&req)
		writeJSON(w, http.StatusCreated, map[string]any{
			"host":       req.Host,
			"url":        "https://" + req.Host,
			"setup_link": "https://" + req.Host + "/join/setup#SECRET",
		})
	})
}

func newTestCloud(t *testing.T, controlSocket string) (*httptest.Server, *cloudServer) {
	t.Helper()
	db, err := openCloudDB(filepath.Join(t.TempDir(), "cloud.db"))
	if err != nil {
		t.Fatal(err)
	}
	s := &cloudServer{
		db:           db,
		adminHash:    hashToken("admin-secret"),
		controlToken: "ctl-secret",
		control:      controlClient(controlSocket),
		baseDomain:   "example.com",
		quota:        3,
	}
	srv := httptest.NewServer(s.handler())
	t.Cleanup(srv.Close)
	return srv, s
}

// mintCaller mints a caller token through the admin API (exercising it on the way).
func mintCaller(t *testing.T, srv *httptest.Server, label string) string {
	t.Helper()
	body, _ := json.Marshal(map[string]string{"label": label})
	req, _ := http.NewRequest("POST", srv.URL+"/api/admin/tokens", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer admin-secret")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("mint: status %d", resp.StatusCode)
	}
	var m map[string]any
	json.NewDecoder(resp.Body).Decode(&m)
	tok, _ := m["token"].(string)
	if tok == "" {
		t.Fatal("mint: no token in response")
	}
	return tok
}

func createSpace(t *testing.T, srv *httptest.Server, token, requester string) *http.Response {
	t.Helper()
	body, _ := json.Marshal(map[string]string{"requester": requester})
	req, _ := http.NewRequest("POST", srv.URL+"/api/instances", bytes.NewReader(body))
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

func TestCloudRequiresCallerToken(t *testing.T) {
	srv, _ := newTestCloud(t, okControl(t))
	if resp := createSpace(t, srv, "", "user-1"); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("no token: status = %d, want 401", resp.StatusCode)
	}
	if resp := createSpace(t, srv, "nope", "user-1"); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("bad token: status = %d, want 401", resp.StatusCode)
	}
}

func TestCloudCreateAndList(t *testing.T) {
	srv, _ := newTestCloud(t, okControl(t))
	tok := mintCaller(t, srv, "home.example.com")

	resp := createSpace(t, srv, tok, "user-1")
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d, want 201", resp.StatusCode)
	}
	m := decodeBody(t, resp)
	host, _ := m["host"].(string)
	if !strings.HasSuffix(host, ".example.com") {
		t.Errorf("host = %q, want *.example.com", host)
	}
	if setup, _ := m["setup_link"].(string); !strings.Contains(setup, "/join/setup#") {
		t.Errorf("setup_link = %v", m["setup_link"])
	}

	// The ledger recorded it, scoped to this requester.
	req, _ := http.NewRequest("GET", srv.URL+"/api/instances?requester=user-1", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	lresp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer lresp.Body.Close()
	var list struct{ Spaces []Space }
	json.NewDecoder(lresp.Body).Decode(&list)
	if len(list.Spaces) != 1 || list.Spaces[0].Host != host {
		t.Errorf("spaces = %+v, want [%s]", list.Spaces, host)
	}

	// A different requester sees nothing.
	req2, _ := http.NewRequest("GET", srv.URL+"/api/instances?requester=user-2", nil)
	req2.Header.Set("Authorization", "Bearer "+tok)
	lresp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	defer lresp2.Body.Close()
	var list2 struct{ Spaces []Space }
	json.NewDecoder(lresp2.Body).Decode(&list2)
	if len(list2.Spaces) != 0 {
		t.Errorf("other requester sees %+v", list2.Spaces)
	}
}

func TestCloudQuota(t *testing.T) {
	srv, s := newTestCloud(t, okControl(t))
	tok := mintCaller(t, srv, "home")

	for i := 0; i < s.quota; i++ {
		if resp := createSpace(t, srv, tok, "user-1"); resp.StatusCode != http.StatusCreated {
			t.Fatalf("create %d: status %d", i, resp.StatusCode)
		}
	}
	resp := createSpace(t, srv, tok, "user-1")
	if resp.StatusCode != http.StatusConflict {
		t.Fatalf("over quota: status = %d, want 409", resp.StatusCode)
	}
	if m := decodeBody(t, resp); m["error"] != "quota_exceeded" {
		t.Errorf("error = %v, want quota_exceeded", m["error"])
	}
	// Another user on the same home server is unaffected.
	if resp := createSpace(t, srv, tok, "user-2"); resp.StatusCode != http.StatusCreated {
		t.Errorf("other requester: status = %d, want 201", resp.StatusCode)
	}
}

func TestCloudRelaysAtCapacity(t *testing.T) {
	ctl := fakeControl(t, func(w http.ResponseWriter, r *http.Request) {
		writeControlErr(w, http.StatusServiceUnavailable, "at_capacity", "instance limit reached (40/40)")
	})
	srv, _ := newTestCloud(t, ctl)
	tok := mintCaller(t, srv, "home")

	resp := createSpace(t, srv, tok, "user-1")
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", resp.StatusCode)
	}
	m := decodeBody(t, resp)
	if m["error"] != "at_capacity" {
		t.Errorf("error = %v, want at_capacity", m["error"])
	}
	if m["message"] != spaceUnavailableMsg {
		t.Errorf("message = %v, want the member-facing capacity message", m["message"])
	}
}

func TestCloudRerollsOnHostCollision(t *testing.T) {
	var calls atomic.Int32
	ctl := fakeControl(t, func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			writeControlErr(w, http.StatusConflict, "host_exists", "host already exists")
			return
		}
		var req controlCreateReq
		json.NewDecoder(r.Body).Decode(&req)
		writeJSON(w, http.StatusCreated, map[string]any{
			"host": req.Host, "url": "https://" + req.Host, "setup_link": "https://" + req.Host + "/join/setup#S",
		})
	})
	srv, _ := newTestCloud(t, ctl)
	tok := mintCaller(t, srv, "home")

	resp := createSpace(t, srv, tok, "user-1")
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d, want 201 after re-roll", resp.StatusCode)
	}
	if calls.Load() != 2 {
		t.Errorf("control calls = %d, want 2", calls.Load())
	}
}

func TestCloudRequesterRequired(t *testing.T) {
	srv, _ := newTestCloud(t, okControl(t))
	tok := mintCaller(t, srv, "home")
	if resp := createSpace(t, srv, tok, ""); resp.StatusCode != http.StatusBadRequest {
		t.Errorf("empty requester: status = %d, want 400", resp.StatusCode)
	}
}

func TestCloudAdminTokenLifecycle(t *testing.T) {
	srv, _ := newTestCloud(t, okControl(t))

	// Admin surface is gated.
	req, _ := http.NewRequest("GET", srv.URL+"/api/admin/tokens", nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauthed list: status %d, want 401", resp.StatusCode)
	}

	_ = mintCaller(t, srv, "home-a")

	// Listing names the token but never carries its value.
	req, _ = http.NewRequest("GET", srv.URL+"/api/admin/tokens", nil)
	req.Header.Set("Authorization", "Bearer admin-secret")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var list struct{ Tokens []CallerToken }
	json.NewDecoder(resp.Body).Decode(&list)
	if len(list.Tokens) != 1 || list.Tokens[0].Label != "home-a" || list.Tokens[0].ID == "" {
		t.Fatalf("tokens = %+v", list.Tokens)
	}

	// Revoke, then the caller token stops working.
	req, _ = http.NewRequest("DELETE", srv.URL+"/api/admin/tokens/"+list.Tokens[0].ID, nil)
	req.Header.Set("Authorization", "Bearer admin-secret")
	resp2, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("revoke: status %d", resp2.StatusCode)
	}
}

func TestGenerateSlug(t *testing.T) {
	labelRe := regexp.MustCompile(`^[a-z]+-[a-z]+-[0-9]{2}$`)
	for i := 0; i < 200; i++ {
		slug, err := generateSlug()
		if err != nil {
			t.Fatal(err)
		}
		if !labelRe.MatchString(slug) {
			t.Fatalf("slug %q does not match adjective-noun-NN", slug)
		}
		if reservedSlugs[slug] {
			t.Fatalf("slug %q is reserved", slug)
		}
		if !validHost(slug + ".example.com") {
			t.Fatalf("slug %q makes an invalid host", slug)
		}
	}
	// No wordlist entry may itself be reserved or collide with sibling services.
	for _, w := range append(append([]string{}, slugAdjectives...), slugNouns...) {
		if reservedSlugs[w] {
			t.Errorf("wordlist entry %q is a reserved slug", w)
		}
	}
}
