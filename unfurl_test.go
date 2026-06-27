package main

import (
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestIsPublicIP(t *testing.T) {
	blocked := []string{"127.0.0.1", "10.0.0.5", "192.168.1.1", "172.16.0.1", "169.254.1.1", "::1", "0.0.0.0", "100.64.0.1"}
	for _, s := range blocked {
		if isPublicIP(net.ParseIP(s)) {
			t.Errorf("%s should be blocked", s)
		}
	}
	public := []string{"8.8.8.8", "1.1.1.1", "93.184.216.34", "2606:2800:220:1:248:1893:25c8:1946"}
	for _, s := range public {
		if !isPublicIP(net.ParseIP(s)) {
			t.Errorf("%s should be allowed", s)
		}
	}
}

func TestParseOG(t *testing.T) {
	page := `<html><head>
	  <title>Fallback Title</title>
	  <meta property="og:title" content="Real &amp; Title" />
	  <meta name="description" content="A nice description">
	  <meta property="og:image" content="/img/cover.png">
	</head><body>hi</body></html>`
	pv := parseOG(page, "https://example.com/post")
	if pv.Title != "Real & Title" {
		t.Fatalf("title = %q", pv.Title)
	}
	if pv.Description != "A nice description" {
		t.Fatalf("description = %q", pv.Description)
	}
	if pv.Image != "https://example.com/img/cover.png" {
		t.Fatalf("image = %q (relative not resolved)", pv.Image)
	}
	if !pv.OK {
		t.Fatal("should be OK")
	}
}

func TestParseOGTitleFallback(t *testing.T) {
	pv := parseOG(`<head><title>Just A Title</title></head>`, "https://x.com")
	if pv.Title != "Just A Title" || !pv.OK {
		t.Fatalf("fallback title = %q ok=%v", pv.Title, pv.OK)
	}
}

func TestUnfurlEndpoint(t *testing.T) {
	ts, srv := newTestServer(t)

	// The preview target is on loopback (httptest), so allow private hosts here.
	allowPrivatePreviewHosts = true
	t.Cleanup(func() { allowPrivatePreviewHosts = false })

	page := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte(`<head><meta property="og:title" content="Hello OG"><meta property="og:description" content="desc"></head>`))
	}))
	t.Cleanup(page.Close)

	resp := adminPost(t, ts.URL+"/api/admin/invites", `{"label":"x"}`)
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)

	// No token → 403.
	r, _ := http.Get(ts.URL + "/api/unfurl?url=" + page.URL)
	if r.StatusCode != http.StatusForbidden {
		t.Fatalf("unfurl no token: want 403, got %d", r.StatusCode)
	}

	// Bad URL → 400.
	r, _ = http.Get(ts.URL + "/api/unfurl?token=" + inv.Token + "&url=notaurl")
	if r.StatusCode != http.StatusBadRequest {
		t.Fatalf("unfurl bad url: want 400, got %d", r.StatusCode)
	}

	// Good fetch → preview returned and cached.
	r, _ = http.Get(ts.URL + "/api/unfurl?token=" + inv.Token + "&url=" + page.URL)
	if r.StatusCode != http.StatusOK {
		t.Fatalf("unfurl: %d", r.StatusCode)
	}
	var pv LinkPreview
	json.NewDecoder(r.Body).Decode(&pv)
	if !pv.OK || pv.Title != "Hello OG" {
		t.Fatalf("preview = %+v", pv)
	}

	// It should now be in the cache.
	if _, ok, _ := srv.db.getLinkPreview(page.URL); !ok {
		t.Fatal("preview was not cached")
	}
}
