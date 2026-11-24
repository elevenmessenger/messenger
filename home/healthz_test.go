package main

import (
	"io"
	"net/http"
	"testing"
)

// GET /healthz answers "ok <build>": the platform's liveness probe and the
// shape Carloku's --build-probe reads to prove a deploy restarted the process.
func TestHealthzReportsBuild(t *testing.T) {
	ts, _ := newTestServer(t)
	resp, err := http.Get(ts.URL + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != 200 || string(b) != "ok "+buildVersion {
		t.Fatalf("GET /healthz = %d %q, want 200 %q", resp.StatusCode, b, "ok "+buildVersion)
	}
}
