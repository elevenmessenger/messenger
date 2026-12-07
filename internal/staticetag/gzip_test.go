package staticetag

import (
	"bytes"
	"compress/gzip"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/fstest"
)

func gzServer(files fstest.MapFS) *httptest.Server {
	mux := http.NewServeMux()
	mux.Handle("GET /static/", http.StripPrefix("/static/", Handler(files, http.FileServer(http.FS(files)))))
	return httptest.NewServer(mux)
}

// fetch sets Accept-Encoding itself, so Go's transport leaves the body
// compressed and the test sees what a browser would receive.
func fetch(t *testing.T, url, acceptEncoding, ifNoneMatch string) (*http.Response, []byte) {
	t.Helper()
	req, _ := http.NewRequest("GET", url, nil)
	req.Header.Set("Accept-Encoding", acceptEncoding)
	if ifNoneMatch != "" {
		req.Header.Set("If-None-Match", ifNoneMatch)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res, b
}

func TestGzipsLargeTextFiles(t *testing.T) {
	big := []byte(strings.Repeat("export const x = 'hello world';\n", 200))
	srv := gzServer(fstest.MapFS{
		"big.js":   {Data: big},
		"small.js": {Data: []byte("export const a = 1;\n")},
		"pic.png":  {Data: bytes.Repeat([]byte{0x89, 'P', 'N', 'G'}, 1000)},
	})
	defer srv.Close()

	res, body := fetch(t, srv.URL+"/static/big.js", "gzip, deflate, br", "")
	if res.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("Content-Encoding %q, want gzip", res.Header.Get("Content-Encoding"))
	}
	if !strings.Contains(res.Header.Get("Vary"), "Accept-Encoding") {
		t.Fatalf("Vary %q, want Accept-Encoding", res.Header.Get("Vary"))
	}
	if ct := res.Header.Get("Content-Type"); !strings.Contains(ct, "javascript") {
		t.Fatalf("Content-Type %q, want javascript", ct)
	}
	zr, err := gzip.NewReader(bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	plain, _ := io.ReadAll(zr)
	if !bytes.Equal(plain, big) || len(body) >= len(big) {
		t.Fatalf("gzip body: %d bytes decoding to %d; want smaller and identical", len(body), len(plain))
	}

	// The gzip variant revalidates against its own tag, never the plain one.
	gzTag := res.Header.Get("ETag")
	if again, _ := fetch(t, srv.URL+"/static/big.js", "gzip", gzTag); again.StatusCode != http.StatusNotModified {
		t.Fatalf("gzip revalidation: %d, want 304", again.StatusCode)
	}
	plainRes, plainBody := fetch(t, srv.URL+"/static/big.js", "identity", "")
	if plainRes.Header.Get("Content-Encoding") != "" || !bytes.Equal(plainBody, big) {
		t.Fatalf("identity request got encoding %q", plainRes.Header.Get("Content-Encoding"))
	}
	if plainRes.Header.Get("ETag") == gzTag {
		t.Fatal("plain and gzip bodies share an ETag")
	}
	if refused, _ := fetch(t, srv.URL+"/static/big.js", "gzip;q=0", ""); refused.Header.Get("Content-Encoding") != "" {
		t.Fatal("gzip;q=0 still got gzip")
	}

	// Small files and already-compressed formats go out as they are.
	for _, name := range []string{"small.js", "pic.png"} {
		if r, _ := fetch(t, srv.URL+"/static/"+name, "gzip", ""); r.Header.Get("Content-Encoding") != "" {
			t.Fatalf("%s: Content-Encoding %q, want none", name, r.Header.Get("Content-Encoding"))
		}
	}
}

func TestAcceptsGzip(t *testing.T) {
	for in, want := range map[string]bool{
		"": false, "gzip": true, "GZIP": true, "br, gzip;q=0.8": true,
		"gzip;q=0": false, "gzip; q=0": false, "*": true, "deflate, br": false,
	} {
		r, _ := http.NewRequest("GET", "/", nil)
		r.Header.Set("Accept-Encoding", in)
		if got := acceptsGzip(r); got != want {
			t.Errorf("acceptsGzip(%q) = %v, want %v", in, got, want)
		}
	}
}
