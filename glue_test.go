package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func newTestGlue(t *testing.T) (*httptest.Server, *glueServer) {
	t.Helper()
	g, err := newGlueServer(t.TempDir() + "/glue.db")
	if err != nil {
		t.Fatalf("newGlueServer: %v", err)
	}
	ts := httptest.NewServer(g.handler())
	t.Cleanup(ts.Close)
	t.Cleanup(func() { g.db.Close() })
	return ts, g
}

// The glue unfurls anonymously (no token — it has no members to know about),
// rewrites the card's image to its signed /img proxy, and that proxy URL
// actually serves the image bytes back over the glue's own origin.
func TestGlueUnfurlAndImageProxy(t *testing.T) {
	ts, g := newTestGlue(t)

	allowPrivatePreviewHosts = true
	t.Cleanup(func() { allowPrivatePreviewHosts = false })

	imgBytes := []byte("not-really-a-png-but-served-as-one")
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/pic.png" {
			w.Header().Set("Content-Type", "image/png")
			w.Write(imgBytes)
			return
		}
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte(`<head><meta property="og:title" content="Glued">` +
			`<meta property="og:image" content="/pic.png"></head>`))
	}))
	t.Cleanup(site.Close)

	r, err := http.Get(ts.URL + "/api/unfurl?url=" + url.QueryEscape(site.URL))
	if err != nil {
		t.Fatalf("unfurl: %v", err)
	}
	var pv LinkPreview
	json.NewDecoder(r.Body).Decode(&pv)
	r.Body.Close()
	if !pv.OK || pv.Title != "Glued" {
		t.Fatalf("preview = %+v", pv)
	}
	// The image is no longer the site's URL — it's the glue's signed proxy.
	if !strings.HasPrefix(pv.Image, ts.URL+"/img?") {
		t.Fatalf("image not proxied: %q", pv.Image)
	}
	ir, err := http.Get(pv.Image)
	if err != nil {
		t.Fatalf("proxied image: %v", err)
	}
	defer ir.Body.Close()
	if ir.StatusCode != http.StatusOK || ir.Header.Get("Content-Type") != "image/png" {
		t.Fatalf("proxied image: status %d, type %q", ir.StatusCode, ir.Header.Get("Content-Type"))
	}
	got, err := io.ReadAll(ir.Body)
	if err != nil || string(got) != string(imgBytes) {
		t.Fatalf("proxied bytes = %q err=%v", got, err)
	}

	// Cached: a second unfurl works with the cache row (and stays sealed at
	// rest — no plaintext in the stored row).
	var urlHash, blob string
	if err := g.db.QueryRow("SELECT url_hash, blob FROM glue_previews").Scan(&urlHash, &blob); err != nil {
		t.Fatalf("raw row: %v", err)
	}
	for _, secret := range []string{site.URL, "Glued", "pic.png"} {
		if strings.Contains(urlHash+blob, secret) {
			t.Fatalf("plaintext %q found in the stored row", secret)
		}
	}
}

// /img is not an open proxy: an unsigned or tampered URL never fetches.
func TestGlueImageProxyRejectsUnsigned(t *testing.T) {
	ts, g := newTestGlue(t)

	// A URL the glue never signed: correct encoding, wrong signature.
	u := "aHR0cDovL2V4YW1wbGUuY29tL3guanBn" // base64url("http://example.com/x.jpg")
	for _, q := range []string{
		"u=" + u + "&s=" + strings.Repeat("00", 32),
		"u=" + u,
		"u=%%%&s=zz",
	} {
		r, err := http.Get(ts.URL + "/img?" + q)
		if err != nil {
			t.Fatalf("img %q: %v", q, err)
		}
		r.Body.Close()
		if r.StatusCode == http.StatusOK {
			t.Fatalf("img %q: served without a valid signature", q)
		}
	}

	// And a signed URL to a non-image is refused after the fetch.
	allowPrivatePreviewHosts = true
	t.Cleanup(func() { allowPrivatePreviewHosts = false })
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte("<html>not an image</html>"))
	}))
	t.Cleanup(site.Close)
	req, _ := http.NewRequest("GET", ts.URL+"/api/unfurl", nil)
	signed := g.proxyImageURL(&http.Request{Host: strings.TrimPrefix(ts.URL, "http://"), URL: req.URL}, site.URL)
	r, err := http.Get(signed)
	if err != nil {
		t.Fatalf("signed non-image: %v", err)
	}
	r.Body.Close()
	if r.StatusCode != http.StatusBadGateway {
		t.Fatalf("signed non-image: want 502, got %d", r.StatusCode)
	}
}

// Language variants cache as separate rows on the glue too — same contract
// as the instance (TestUnfurlLanguage), shared-cache edition.
func TestGlueUnfurlLanguageVariants(t *testing.T) {
	ts, g := newTestGlue(t)

	allowPrivatePreviewHosts = true
	t.Cleanup(func() { allowPrivatePreviewHosts = false })

	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte(`<head><meta property="og:title" content="lang:` +
			r.Header.Get("Accept-Language") + `"></head>`))
	}))
	t.Cleanup(site.Close)

	fetch := func(lang string) string {
		t.Helper()
		req, _ := http.NewRequest("GET", ts.URL+"/api/unfurl?url="+url.QueryEscape(site.URL), nil)
		if lang != "" {
			req.Header.Set("Accept-Language", lang)
		}
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("unfurl(%q): %v", lang, err)
		}
		defer r.Body.Close()
		var pv LinkPreview
		json.NewDecoder(r.Body).Decode(&pv)
		return pv.Title
	}

	if got := fetch("fi"); got != "lang:fi" {
		t.Fatalf("fi = %q", got)
	}
	if got := fetch("en-IE,en;q=0.9"); got != "lang:en-IE, en;q=0.8" {
		t.Fatalf("en-IE = %q", got)
	}
	var rows int
	g.db.QueryRow("SELECT COUNT(*) FROM glue_previews").Scan(&rows)
	if rows != 2 {
		t.Fatalf("cache rows = %d, want 2", rows)
	}
}

// The client flip is env-gated: with LCHAT_GLUE_URL set, the chat page names
// the glue in connect-src and hands the origin to shell.js; unset, the page
// is byte-identical to today's (self-host default = local unfurl).
func TestGlueClientFlipInjection(t *testing.T) {
	ts, srv := newTestServer(t)

	get := func() (csp, body string) {
		t.Helper()
		r, err := http.Get(ts.URL + "/")
		if err != nil {
			t.Fatalf("GET /: %v", err)
		}
		defer r.Body.Close()
		b, _ := io.ReadAll(r.Body)
		return r.Header.Get("Content-Security-Policy"), string(b)
	}

	csp, body := get()
	if strings.Contains(csp, "glue") {
		t.Fatalf("CSP names a glue with none configured: %s", csp)
	}
	if !strings.Contains(body, `window.__glueURL = ""`) {
		t.Fatal("page should inject an empty glue URL when unconfigured")
	}

	srv.glueURL = "https://glue.example"
	csp, body = get()
	if !strings.Contains(csp, "connect-src 'self' https://*.giphy.com") ||
		!strings.Contains(csp, " https://glue.example; ") {
		t.Fatalf("CSP missing the glue origin: %s", csp)
	}
	if !strings.Contains(body, `window.__glueURL = "https://glue.example"`) {
		t.Fatal("page missing the injected glue URL")
	}
}

// Service secrets survive a restart: the same DB yields the same salt and
// signing key, so cached rows still open and signed URLs stay valid.
func TestGlueSecretsPersist(t *testing.T) {
	dir := t.TempDir()
	g1, err := newGlueServer(dir + "/glue.db")
	if err != nil {
		t.Fatalf("first open: %v", err)
	}
	salt, key := g1.salt, g1.signKey
	g1.db.Close()
	g2, err := newGlueServer(dir + "/glue.db")
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer g2.db.Close()
	if g2.salt != salt || string(g2.signKey) != string(key) {
		t.Fatal("glue secrets changed across restart")
	}
	if len(key) != 32 || salt == "" {
		t.Fatalf("weak secrets: key %d bytes, salt %q", len(key), salt)
	}
}
