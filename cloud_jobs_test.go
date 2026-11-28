package main

import (
	"crypto/sha256"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// 🤖 A cloud without controld: every controld call refuses cleanly instead
// of panicking, and the reaper skips rather than reaps.
func TestCloudWithoutControl(t *testing.T) {
	db := openTestCloudDB(t)
	insertSpaceRow(t, db, "old.11ch.at", time.Now().Add(-30*24*time.Hour).Unix())
	s := &cloudServer{db: db, reapAfter: 14 * 24 * time.Hour}
	if _, _, err := s.controlCreate("x.11ch.at", entFree, ""); err != errNoControl {
		t.Fatalf("create: %v", err)
	}
	if _, _, err := s.controlDelete("x.11ch.at", false); err != errNoControl {
		t.Fatalf("delete: %v", err)
	}
	if reaped, kept := s.reapOnce(time.Now()); reaped != 0 || kept != 0 {
		t.Fatalf("reaped %d kept %d with no stats source", reaped, kept)
	}
}

func TestEnvJSON(t *testing.T) {
	t.Setenv("LCHAT_X", "")
	t.Setenv("LCHAT_X_B64", base64.StdEncoding.EncodeToString([]byte(`{"a":"b"}`)))
	if v, err := envJSON("LCHAT_X"); err != nil || v != `{"a":"b"}` {
		t.Fatalf("b64: %q %v", v, err)
	}
	t.Setenv("LCHAT_X", `{"c":1}`)
	if _, err := envJSON("LCHAT_X"); err == nil {
		t.Fatal("both set was accepted")
	}
	t.Setenv("LCHAT_X_B64", "")
	if v, _ := envJSON("LCHAT_X"); v != `{"c":1}` {
		t.Fatalf("plain: %q", v)
	}
	t.Setenv("LCHAT_X", "")
	t.Setenv("LCHAT_X_B64", "!!")
	if _, err := envJSON("LCHAT_X"); err == nil {
		t.Fatal("bad base64 was accepted")
	}
}

// The space cap counts ledger rows (the caller's pending row included) and
// answers 503 before any create is attempted.
func TestProvisionSpaceCap(t *testing.T) {
	db := openTestCloudDB(t)
	insertSpaceRow(t, db, "a.11ch.at", 1000)
	insertSpaceRow(t, db, "b.11ch.at", 1000) // stands in for the caller's pending row
	s := &cloudServer{db: db, maxSpaces: 1}
	status, _, err := s.provision(2, "b.11ch.at", entFree, "")
	if err != nil || status != http.StatusServiceUnavailable {
		t.Fatalf("over the cap: %d %v", status, err)
	}
	s.maxSpaces = 2
	if _, _, err := s.provision(2, "b.11ch.at", entFree, ""); err != errNoControl {
		t.Fatalf("under the cap should reach the create path: %v", err)
	}
}

// /jobs/{name}: the platform token or nothing; a job whose sweep is off by
// config says so instead of running.
func TestJobsHandler(t *testing.T) {
	db := openTestCloudDB(t)
	s := &cloudServer{db: db}
	h := s.handler()
	post := func(path, tok string) int {
		req := httptest.NewRequest("POST", path, nil)
		if tok != "" {
			req.Header.Set("Authorization", "Bearer "+tok)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		return w.Code
	}
	if c := post("/jobs/meter", "anything"); c != http.StatusUnauthorized {
		t.Fatalf("no platform token configured: %d", c)
	}
	s.jobsTokenHash = sha256.Sum256([]byte("plat"))
	if c := post("/jobs/meter", "wrong"); c != http.StatusUnauthorized {
		t.Fatalf("wrong token: %d", c)
	}
	if c := post("/jobs/reap", "plat"); c != http.StatusOK {
		t.Fatalf("reaper off: %d", c)
	}
	if c := post("/jobs/nope", "plat"); c != http.StatusNotFound {
		t.Fatalf("unknown job: %d", c)
	}
	if c := post("/jobs/meter", "plat"); c != http.StatusAccepted {
		t.Fatalf("meter: %d", c)
	}
	// The job lock: a sweep already running is skipped, not doubled.
	s.jobs.meter.Lock()
	ran := runJob(&s.jobs.meter, func() {})
	s.jobs.meter.Unlock()
	if ran {
		t.Fatal("a second sweep ran alongside the first")
	}
}
