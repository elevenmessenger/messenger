package dnsprovider

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"lchat/internal/httpjson"
)

func TestDNSimpleRecordsClient(t *testing.T) {
	var gotCreate map[string]any
	var deletedPath, createAuth string
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v2/whoami", func(w http.ResponseWriter, r *http.Request) {
		httpjson.Write(w, 200, map[string]any{"data": map[string]any{"account": map[string]any{"id": 176940}}})
	})
	mux.HandleFunc("POST /v2/176940/zones/11ch.at/records", func(w http.ResponseWriter, r *http.Request) {
		createAuth = r.Header.Get("Authorization")
		json.NewDecoder(r.Body).Decode(&gotCreate)
		httpjson.Write(w, 201, map[string]any{"data": map[string]any{"id": 4242}})
	})
	mux.HandleFunc("DELETE /v2/176940/zones/11ch.at/records/4242", func(w http.ResponseWriter, r *http.Request) {
		deletedPath = r.URL.Path
		w.WriteHeader(204)
	})
	ts := httptest.NewServer(mux)
	defer ts.Close()

	d := &DNSimple{base: ts.URL, token: "tok123"}
	ctx := context.Background()
	id, err := d.createTXT(ctx, "11ch.at", "_acme-challenge", "challenge-value")
	if err != nil {
		t.Fatal(err)
	}
	if id != 4242 || createAuth != "Bearer tok123" {
		t.Fatalf("id=%d auth=%q", id, createAuth)
	}
	if gotCreate["name"] != "_acme-challenge" || gotCreate["type"] != "TXT" ||
		gotCreate["content"] != "challenge-value" || gotCreate["ttl"] != float64(60) {
		t.Fatalf("create body = %v", gotCreate)
	}
	if err := d.deleteRecord(ctx, "11ch.at", id); err != nil || deletedPath == "" {
		t.Fatalf("delete: %v (path %q)", err, deletedPath)
	}

	// A user (non-account) token can't manage zones — surfaced, not silent.
	mux2 := http.NewServeMux()
	mux2.HandleFunc("GET /v2/whoami", func(w http.ResponseWriter, r *http.Request) {
		httpjson.Write(w, 200, map[string]any{"data": map[string]any{"account": nil}})
	})
	ts2 := httptest.NewServer(mux2)
	defer ts2.Close()
	d2 := &DNSimple{base: ts2.URL, token: "usertok"}
	if _, err := d2.createTXT(ctx, "11ch.at", "_acme-challenge", "x"); err == nil {
		t.Fatal("user token accepted for zone management")
	}
}

// The Provider adapter must wire create→cleanup: present() creates the TXT
// and the closure it returns deletes exactly that record.
func TestDNSimplePresentAdapter(t *testing.T) {
	var deleted bool
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v2/whoami", func(w http.ResponseWriter, r *http.Request) {
		httpjson.Write(w, 200, map[string]any{"data": map[string]any{"account": map[string]any{"id": 1}}})
	})
	mux.HandleFunc("POST /v2/1/zones/11ch.at/records", func(w http.ResponseWriter, r *http.Request) {
		httpjson.Write(w, 201, map[string]any{"data": map[string]any{"id": 77}})
	})
	mux.HandleFunc("DELETE /v2/1/zones/11ch.at/records/77", func(w http.ResponseWriter, r *http.Request) {
		deleted = true
		w.WriteHeader(204)
	})
	ts := httptest.NewServer(mux)
	defer ts.Close()

	d := &DNSimple{base: ts.URL, token: "t"}
	cleanup, err := d.Present(context.Background(), "11ch.at", "_acme-challenge", "v")
	if err != nil {
		t.Fatal(err)
	}
	if err := cleanup(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !deleted {
		t.Fatal("cleanup did not delete the record")
	}
}

// Provider selection: DNSimple stays the DEFAULT (and its missing-token trigger
// is unchanged); Route53 is chosen only by an explicit LCHAT_DNS_PROVIDER.
func TestDNSProviderSelection(t *testing.T) {
	// Default, no token → wildcard stays off (nil + a human reason).
	t.Setenv("LCHAT_DNS_PROVIDER", "")
	t.Setenv("LCHAT_DNSIMPLE_TOKEN", "")
	if p, reason := FromEnv(); p != nil || reason == "" {
		t.Fatalf("default+no-token: want nil provider + reason, got %v %q", p, reason)
	}

	// Default + token → DNSimple, the historical trigger byte-for-byte.
	t.Setenv("LCHAT_DNSIMPLE_TOKEN", "tok")
	if p, reason := FromEnv(); reason != "" {
		t.Fatalf("default+token: unexpected reason %q", reason)
	} else if _, ok := p.(*DNSimple); !ok {
		t.Fatalf("default+token: want *dnsimpleDNS, got %T", p)
	}

	// Explicit dnsimple → identical to the default.
	t.Setenv("LCHAT_DNS_PROVIDER", "dnsimple")
	if p, _ := FromEnv(); func() bool { _, ok := p.(*DNSimple); return !ok }() {
		t.Fatalf("explicit dnsimple: want *dnsimpleDNS, got %T", p)
	}

	// Explicit route53 → the Route53 backend, no DNS token required.
	t.Setenv("LCHAT_DNS_PROVIDER", "route53")
	t.Setenv("LCHAT_DNSIMPLE_TOKEN", "")
	if p, reason := FromEnv(); reason != "" {
		t.Fatalf("route53: unexpected reason %q", reason)
	} else if _, ok := p.(*Route53); !ok {
		t.Fatalf("route53: want *route53DNS, got %T", p)
	}

	// Unknown selector → nil + reason, never a silent DNSimple fallback.
	t.Setenv("LCHAT_DNS_PROVIDER", "bogus")
	if p, reason := FromEnv(); p != nil || reason == "" {
		t.Fatalf("bogus selector: want nil + reason, got %v %q", p, reason)
	}
}
