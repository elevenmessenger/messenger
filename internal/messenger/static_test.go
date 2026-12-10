package messenger

import (
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"strings"
	"testing"
)

// 🤖 Every page that loads modules carries an import map, under the CSP
// nonce, that sends "/static/" to the immutable /s/<version>/ copy, and that
// copy is served with the same bytes and forever-caching.
func TestPagesImportMapToVersionedStatic(t *testing.T) {
	ts, s := newTestServer(t)
	mapRE := regexp.MustCompile(`<script type="importmap" nonce="([^"]+)">(.*)</script>`)
	for _, path := range []string{"/", "/admin", "/join/x"} {
		res, err := http.Get(ts.URL + path)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(res.Body)
		res.Body.Close()
		m := mapRE.FindStringSubmatch(string(body))
		if m == nil {
			t.Fatalf("%s: no import map", path)
		}
		if !strings.Contains(res.Header.Get("Content-Security-Policy"), "'nonce-"+m[1]+"'") {
			t.Errorf("%s: import map nonce not in the CSP", path)
		}
		var im struct{ Imports map[string]string }
		if err := json.Unmarshal([]byte(m[2]), &im); err != nil {
			t.Fatalf("%s: import map: %v", path, err)
		}
		if got := im.Imports["/static/"]; got != "/s/"+s.version+"/" {
			t.Errorf("%s: /static/ maps to %q", path, got)
		}
		if got := im.Imports["/static/apps-custom/"]; got != "/static/apps-custom/" {
			t.Errorf("%s: custom apps map to %q; they must keep their own handler", path, got)
		}
	}

	plain, _ := http.Get(ts.URL + "/static/shell.js")
	want, _ := io.ReadAll(plain.Body)
	plain.Body.Close()
	res, err := http.Get(ts.URL + "/s/" + s.version + "/shell.js")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != 200 || string(got) != string(want) || len(got) == 0 {
		t.Fatalf("/s/<version>/shell.js: status %d, %d bytes (want the /static/ bytes, %d)", res.StatusCode, len(got), len(want))
	}
	if cc := res.Header.Get("Cache-Control"); !strings.Contains(cc, "immutable") {
		t.Errorf("versioned copy Cache-Control %q, want immutable", cc)
	}
	if ct := res.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/javascript") {
		t.Errorf("versioned copy Content-Type %q; a module needs a JavaScript type", ct)
	}
}
