package main

// 🤖 The home page's static files: /static/ (revalidated on every use), its
// immutable twin /v/<version>/, and the page rewrite that points at it
// (internal/staticetag/versioned.go has the why). Home's prefix is /v/, not
// the messenger's /s/, because /s/<code> is home's space-invite page.
//
// Home's CSP allows inline scripts by hash, not nonce, so the import map is
// added once at boot, before inlineScriptHashes reads the page.

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"io/fs"
	"log"
	"net/http"
	"strings"
	"sync"

	"lchat/internal/staticetag"
)

// staticVersion is the version of the embedded static tree, hashed once.
// Empty (never expected) turns the versioned scheme off: no import map, and
// /v/ answers every request no-cache.
var staticVersion = sync.OnceValue(func() string {
	sub, err := fs.Sub(webFS, "web/static")
	if err == nil {
		var v string
		if v, err = staticetag.TreeHash(sub); err == nil {
			return v
		}
	}
	log.Printf("static version: %v (versioned static URLs off)", err)
	return ""
})

func mountStatic(mux *http.ServeMux, staticFS fs.FS) {
	files := staticetag.Handler(staticFS, http.FileServer(http.FS(staticFS)))
	mux.Handle("GET /static/", staticetag.NoCache(http.StripPrefix("/static/", files)))
	mux.Handle("GET /v/{ver}/", staticetag.Versioned("/v/", staticVersion(), files))
}

// versionedPage adds the import map (and moves the modulepreload hrefs) so
// the page's modules load from the immutable copy.
func versionedPage(page []byte) []byte {
	v := staticVersion()
	if v == "" {
		return page
	}
	return []byte(staticetag.ImportMap(string(page), "/v/"+v+"/", ""))
}

// inlineScriptHashes renders 'sha256-…' CSP sources for every inline
// <script> on a page, and for the import map versionedPage adds. The
// landing page's pre-paint boot gate is inline BY NECESSITY (it must run
// before first paint), and a hash allowance computed from the served bytes
// can never drift from an edited script — the previous hardcoded "no inline
// scripts" CSP silently discarded the gate for months, which surfaced as an
// unfixable-looking sign-in flash (2026-07-18).
func inlineScriptHashes(page []byte) string {
	var out strings.Builder
	for _, open := range []string{"<script>", `<script type="importmap">`} {
		rest := page
		for {
			i := bytes.Index(rest, []byte(open))
			if i < 0 {
				break
			}
			rest = rest[i+len(open):]
			j := bytes.Index(rest, []byte("</script>"))
			if j < 0 {
				break
			}
			sum := sha256.Sum256(rest[:j])
			out.WriteString(" 'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'")
			rest = rest[j:]
		}
	}
	return out.String()
}
