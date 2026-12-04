package staticetag

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"testing"
	"testing/fstest"
)

func versionedServer() *httptest.Server {
	fsys := fstest.MapFS{
		"a.js":      {Data: []byte("export const a = 1;\n")},
		"apps/c.js": {Data: []byte("export const c = 3;\n")},
	}
	mux := http.NewServeMux()
	mux.Handle("GET /s/{ver}/", Versioned("/s/", "v1", Handler(fsys, http.FileServer(http.FS(fsys)))))
	return httptest.NewServer(mux)
}

func TestVersionedCaching(t *testing.T) {
	srv := versionedServer()
	defer srv.Close()
	for _, c := range []struct{ path, cache, body string }{
		{"/s/v1/a.js", "public, max-age=31536000, immutable", "export const a = 1;\n"},
		{"/s/v1/apps/c.js", "public, max-age=31536000, immutable", "export const c = 3;\n"},
		// A page from before a deploy asks for its old version: it gets
		// today's bytes, never cached as if they were the old version's.
		{"/s/v0/a.js", "no-cache", "export const a = 1;\n"},
	} {
		res, err := http.Get(srv.URL + c.path)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if res.StatusCode != 200 || string(b) != c.body {
			t.Errorf("%s: status %d body %q", c.path, res.StatusCode, b)
		}
		if got := res.Header.Get("Cache-Control"); got != c.cache {
			t.Errorf("%s: Cache-Control %q, want %q", c.path, got, c.cache)
		}
		if res.Header.Get("ETag") == "" {
			t.Errorf("%s: no ETag", c.path)
		}
	}
	res, _ := http.Get(srv.URL + "/s/v1/missing.js")
	res.Body.Close()
	if res.StatusCode != 404 {
		t.Errorf("missing file: status %d, want 404", res.StatusCode)
	}
}

func TestImportMap(t *testing.T) {
	page := "<head>\n<script nonce=\"N\">var x;</script>\n</head><body>\n" +
		"<script type=\"module\" src=\"/static/bootscene.js\"></script>\n" +
		"<script type=\"module\" src=\"/static/shell.js\"></script>\n</body>"
	out := ImportMap(page, "/s/abc123/", "N", "/static/apps-custom/")

	at := strings.Index(out, `<script type="importmap"`)
	if at < 0 || at > strings.Index(out, `<script type="module"`) {
		t.Fatalf("import map missing or after the first module script:\n%s", out)
	}
	if !strings.Contains(out, `<script type="importmap" nonce="N">`) {
		t.Errorf("import map lacks the page nonce (CSP would refuse it)")
	}
	m := regexp.MustCompile(`<script type="importmap" nonce="N">(.*)</script>`).FindStringSubmatch(out)
	var got struct{ Imports map[string]string }
	if m == nil || json.Unmarshal([]byte(m[1]), &got) != nil {
		t.Fatalf("import map not parseable: %v", m)
	}
	want := map[string]string{
		"/static/":             "/s/abc123/",
		"/static/bootscene.js": "/static/bootscene.js",
		"/static/shell.js":     "/static/shell.js",
		"/static/apps-custom/": "/static/apps-custom/",
	}
	if len(got.Imports) != len(want) {
		t.Errorf("imports %v, want %v", got.Imports, want)
	}
	for k, v := range want {
		if got.Imports[k] != v {
			t.Errorf("imports[%q] = %q, want %q", k, got.Imports[k], v)
		}
	}
	// The page is otherwise untouched: entry srcs stay on /static/.
	if strings.Replace(out, out[at:strings.Index(out[at:], "\n")+at+1], "", 1) != page {
		t.Errorf("page changed beyond the inserted map:\n%s", out)
	}

	if plain := "<p>no modules</p>"; ImportMap(plain, "/s/abc123/", "N") != plain {
		t.Errorf("a page without module scripts must be unchanged")
	}
	if ImportMap(page, "", "N") != page {
		t.Errorf("an empty version must leave the page unchanged")
	}
}

// A page that preloads its modules (home): the map goes before the first
// preload, and the preload hrefs move to the versioned prefix, because a
// modulepreload href is a URL the import map never sees.
func TestImportMapPreloadsAndHashedPages(t *testing.T) {
	page := "<head>\n<link rel=\"modulepreload\" href=\"/static/a.js\">\n" +
		"<link rel=\"modulepreload\" href=\"/static/vendor/b.mjs\">\n" +
		"<link rel=\"modulepreload\" href=\"/static/home.js\">\n</head><body>\n" +
		"<script type=\"module\" src=\"/static/home.js\"></script>\n</body>"
	out := ImportMap(page, "/v/abc/", "")
	at := strings.Index(out, `<script type="importmap">`)
	if at < 0 || at > strings.Index(out, `<link rel="modulepreload"`) {
		t.Fatalf("map missing, nonced, or after a preload:\n%s", out)
	}
	for _, want := range []string{
		`<link rel="modulepreload" href="/v/abc/a.js">`,
		`<link rel="modulepreload" href="/v/abc/vendor/b.mjs">`,
		`<script type="module" src="/static/home.js">`,
		`"/static/home.js":"/static/home.js"`,
		`<link rel="modulepreload" href="/static/home.js">`, // the entry stays put
	} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %s in:\n%s", want, out)
		}
	}
	if strings.Count(out, `href="/static/`) != 1 {
		t.Errorf("only the entry's preload may point at /static/:\n%s", out)
	}
}

func TestTreeHash(t *testing.T) {
	a := fstest.MapFS{"x.js": {Data: []byte("1")}, "d/y.js": {Data: []byte("2")}}
	b := fstest.MapFS{"x.js": {Data: []byte("1")}, "d/y.js": {Data: []byte("3")}}
	c := fstest.MapFS{"x.js": {Data: []byte("1")}, "d/z.js": {Data: []byte("2")}}
	ha, _ := TreeHash(a)
	ha2, _ := TreeHash(a)
	hb, _ := TreeHash(b)
	hc, _ := TreeHash(c)
	if ha == "" || ha != ha2 {
		t.Fatalf("hash unstable: %q %q", ha, ha2)
	}
	if ha == hb || ha == hc {
		t.Errorf("a changed byte or a renamed file must change the hash: %q %q %q", ha, hb, hc)
	}
}
