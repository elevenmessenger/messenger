package main

import (
	"io"
	"net/http"
	"testing"
)

// GET /healthz answers "ok <build>", the shape Carloku's --build-probe reads.
func TestHealthzReportsBuild(t *testing.T) {
	ts := newTestBroker(t, "http://127.0.0.1:1/unused")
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
