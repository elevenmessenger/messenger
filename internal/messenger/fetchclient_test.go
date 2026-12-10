package messenger

import (
	"io"
	"net/http"
	"strings"
	"testing"
)

// The client flip is env-gated: with LCHAT_FETCH_URL set, the chat page names
// the fetch service in connect-src and hands the origin to shell.js; unset, the page
// is byte-identical to today's (self-host default = local unfurl).
func TestFetchClientFlipInjection(t *testing.T) {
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
	if strings.Contains(csp, "fetch.example") {
		t.Fatalf("CSP names a fetch service with none configured: %s", csp)
	}
	if !strings.Contains(body, `window.__fetchURL = ""`) {
		t.Fatal("page should inject an empty fetch URL when unconfigured")
	}

	srv.fetchURL = "https://fetch.example"
	csp, body = get()
	if !strings.Contains(csp, "connect-src 'self' https://*.giphy.com") ||
		!strings.Contains(csp, " https://fetch.example; ") {
		t.Fatalf("CSP missing the fetch service origin: %s", csp)
	}
	if !strings.Contains(body, `window.__fetchURL = "https://fetch.example"`) {
		t.Fatal("page missing the injected fetch URL")
	}
}
