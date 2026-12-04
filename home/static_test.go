package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"strings"
	"testing"
)

// 🤖 The home page carries an import map, allowed by its CSP hash, sending
// "/static/" to the immutable /v/<version>/ copy; its modulepreload links
// point there too (or each module would download twice); and the copy is
// served with the same bytes and forever-caching.
func TestHomePageImportMapToVersionedStatic(t *testing.T) {
	ts, _ := newTestServer(t)
	res, err := http.Get(ts.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(res.Body)
	res.Body.Close()
	page := string(body)

	m := regexp.MustCompile(`<script type="importmap">(.*?)</script>`).FindStringSubmatch(page)
	if m == nil {
		t.Fatal("no import map on the home page")
	}
	sum := sha256.Sum256([]byte(m[1]))
	if !strings.Contains(res.Header.Get("Content-Security-Policy"), "'sha256-"+base64.StdEncoding.EncodeToString(sum[:])+"'") {
		t.Error("the import map's hash is not in the CSP; the browser would refuse it")
	}
	var im struct{ Imports map[string]string }
	if err := json.Unmarshal([]byte(m[1]), &im); err != nil {
		t.Fatal(err)
	}
	target := im.Imports["/static/"]
	if target != "/v/"+staticVersion()+"/" || staticVersion() == "" {
		t.Fatalf("/static/ maps to %q (version %q)", target, staticVersion())
	}
	if im.Imports["/static/home.js"] != "/static/home.js" {
		t.Errorf("the entry home.js must map to itself, got %q", im.Imports["/static/home.js"])
	}
	if strings.Index(page, `<script type="importmap">`) > strings.Index(page, `<link rel="modulepreload"`) {
		t.Error("the import map must come before the first modulepreload")
	}
	for _, m := range regexp.MustCompile(`rel="modulepreload" href="/static/([^"]+)"`).FindAllStringSubmatch(page, -1) {
		if m[1] != "home.js" {
			t.Errorf("modulepreload of %s still points at /static/", m[1])
		}
	}
	if !strings.Contains(page, `<link rel="modulepreload" href="`+target+`homestate.js">`) {
		t.Error("modulepreload hrefs were not moved to the versioned prefix")
	}

	plain, _ := http.Get(ts.URL + "/static/homestate.js")
	want, _ := io.ReadAll(plain.Body)
	plain.Body.Close()
	res, err = http.Get(ts.URL + target + "homestate.js")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != 200 || len(got) == 0 || string(got) != string(want) {
		t.Fatalf("versioned homestate.js: status %d, %d bytes, want the /static/ bytes", res.StatusCode, len(got))
	}
	if cc := res.Header.Get("Cache-Control"); !strings.Contains(cc, "immutable") {
		t.Errorf("versioned copy Cache-Control %q, want immutable", cc)
	}
	// /s/<code> is still the space-invite page, not a static path.
	if res, _ := http.Get(ts.URL + "/s/" + staticVersion() + "/homestate.js"); res != nil && strings.Contains(res.Header.Get("Cache-Control"), "immutable") {
		t.Error("/s/ must stay home's invite route")
	}
}
