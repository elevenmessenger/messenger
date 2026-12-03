package staticetag

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"testing/fstest"
)

func newServer() *httptest.Server {
	fsys := fstest.MapFS{
		"a.js":      {Data: []byte("export const a = 1;\n")},
		"b.js":      {Data: []byte("export const b = 2;\n")},
		"apps/c.js": {Data: []byte("export const c = 3;\n")},
	}
	mux := http.NewServeMux()
	mux.Handle("GET /static/", http.StripPrefix("/static/", Handler(fsys, http.FileServer(http.FS(fsys)))))
	return httptest.NewServer(mux)
}

func get(t *testing.T, url, ifNoneMatch string) *http.Response {
	t.Helper()
	req, _ := http.NewRequest("GET", url, nil)
	if ifNoneMatch != "" {
		req.Header.Set("If-None-Match", ifNoneMatch)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	return res
}

func TestETagAndNotModified(t *testing.T) {
	srv := newServer()
	defer srv.Close()

	first := get(t, srv.URL+"/static/a.js", "")
	tag := first.Header.Get("ETag")
	if first.StatusCode != 200 || tag == "" {
		t.Fatalf("first GET: status %d, ETag %q; want 200 with an ETag", first.StatusCode, tag)
	}
	if again := get(t, srv.URL+"/static/a.js", tag); again.StatusCode != http.StatusNotModified {
		t.Fatalf("revalidation: status %d, want 304", again.StatusCode)
	}
	// A gzipping proxy weakens the tag; weak comparison must still match.
	if weak := get(t, srv.URL+"/static/a.js", "W/"+tag); weak.StatusCode != http.StatusNotModified {
		t.Fatalf("weak revalidation: status %d, want 304", weak.StatusCode)
	}
	// A different file's tag never matches (a deploy that changed the file).
	other := get(t, srv.URL+"/static/b.js", "").Header.Get("ETag")
	if other == tag {
		t.Fatalf("different files share ETag %q", tag)
	}
	if stale := get(t, srv.URL+"/static/a.js", other); stale.StatusCode != 200 {
		t.Fatalf("stale tag: status %d, want 200", stale.StatusCode)
	}
}

func TestNestedPathsAndMisses(t *testing.T) {
	srv := newServer()
	defer srv.Close()

	if res := get(t, srv.URL+"/static/apps/c.js", ""); res.StatusCode != 200 || res.Header.Get("ETag") == "" {
		t.Fatalf("nested file: status %d, ETag %q", res.StatusCode, res.Header.Get("ETag"))
	}
	if res := get(t, srv.URL+"/static/missing.js", ""); res.StatusCode != 404 || res.Header.Get("ETag") != "" {
		t.Fatalf("missing file: status %d, ETag %q; want 404 without ETag", res.StatusCode, res.Header.Get("ETag"))
	}
	if res := get(t, srv.URL+"/static/apps/", ""); res.Header.Get("ETag") != "" {
		t.Fatalf("directory got ETag %q", res.Header.Get("ETag"))
	}
}
