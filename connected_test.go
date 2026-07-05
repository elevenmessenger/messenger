package main

import (
	"net/http"
	"testing"
)

// The connected-services store (connected.go) persists an opaque, client-encrypted
// blob per (member, service), token-gated, and never reads it. Round-trip + the
// per-member isolation that keeps one member's credential blob out of another's.
func TestConnectedServicesStore(t *testing.T) {
	ts, srv := newTestServer(t)
	tokA, _, _ := joinedMember(t, srv, "Ann")
	tokB, _, _ := joinedMember(t, srv, "Bo")

	blob := "sealed-ciphertext-blob"
	resp := doReq(t, "PUT", ts.URL+"/api/connected/dnsimple", `{"token":"`+tokA+`","blob":"`+blob+`"}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT store: got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// Ann reads her blob back verbatim.
	var got struct {
		Service   string `json:"service"`
		Blob      string `json:"blob"`
		Connected bool   `json:"connected"`
	}
	resp = doReq(t, "GET", ts.URL+"/api/connected/dnsimple?token="+tokA, "")
	decodeJSON(t, resp, &got)
	if !got.Connected || got.Blob != blob {
		t.Fatalf("GET after store: connected=%v blob=%q", got.Connected, got.Blob)
	}

	// It's listed.
	var list struct {
		Services []string `json:"services"`
	}
	resp = doReq(t, "GET", ts.URL+"/api/connected?token="+tokA, "")
	decodeJSON(t, resp, &list)
	if len(list.Services) != 1 || list.Services[0] != "dnsimple" {
		t.Fatalf("list: %v", list.Services)
	}

	// Per-member isolation: Bo sees nothing for the same service.
	var bo struct {
		Connected bool `json:"connected"`
	}
	resp = doReq(t, "GET", ts.URL+"/api/connected/dnsimple?token="+tokB, "")
	decodeJSON(t, resp, &bo)
	if bo.Connected {
		t.Fatalf("member isolation broken: Bo can see Ann's credential")
	}

	// Disconnect removes it.
	resp = doReq(t, "DELETE", ts.URL+"/api/connected/dnsimple?token="+tokA, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE: %d", resp.StatusCode)
	}
	resp.Body.Close()
	resp = doReq(t, "GET", ts.URL+"/api/connected/dnsimple?token="+tokA, "")
	decodeJSON(t, resp, &got)
	if got.Connected {
		t.Fatalf("still connected after DELETE")
	}
}

// Every connected-services endpoint is token-gated.
func TestConnectedServicesAuth(t *testing.T) {
	ts, _ := newTestServer(t)

	resp := doReq(t, "GET", ts.URL+"/api/connected/dnsimple", "")
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("GET no token: got %d want 403", resp.StatusCode)
	}
	resp.Body.Close()

	resp = doReq(t, "PUT", ts.URL+"/api/connected/dnsimple", `{"token":"nope","blob":"x"}`)
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("PUT bad token: got %d want 403", resp.StatusCode)
	}
	resp.Body.Close()
}
