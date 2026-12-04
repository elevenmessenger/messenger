// 🤖 Versioned static URLs: cache modules forever, still deploy instantly.
//
// Why: /static/* is "no-cache", so every page load asks the server "still
// this?" for every module, and the chat page imports 88 of them three levels
// deep. Each answer is a bodiless 304, but they arrive one level at a time,
// so a returning member waited about three round trips before the app ran
// (~840 ms of an ~840 ms warm load at 150 ms latency).
//
// The fix keeps the page's source untouched. The server serves the same
// files a second time under /s/<tree hash>/ with "immutable" caching, and
// injects an import map that sends every "/static/…" import there. The
// version is a hash of every file in the tree (the messenger's
// frontendVersion), so a deploy that changes any file changes every module
// URL, and the browser can never mix an old module with a new
// one. Pages themselves stay no-cache, so a deploy still takes effect on the
// next load.
//
// Two rules keep it safe:
//
//   - A page's own <script type="module" src="/static/…"> entry files stay at
//     /static/ (the map points them at themselves). Otherwise the page would
//     load an entry once from its src and again, mapped, from any module that
//     imports it, and the two copies would not share state. bootscene.js is
//     such a file: index.html loads it directly and shell.js imports it.
//   - A browser without import maps resolves every "/static/…" specifier
//     to /static/, exactly as before, so it just keeps today's behaviour.
package staticetag

import (
	"encoding/json"
	"net/http"
	"regexp"
	"strings"
)

// VersionedPrefix is the URL prefix of the immutable copy of the tree.
func VersionedPrefix(ver string) string { return "/s/" + ver + "/" }

// Versioned serves the "GET /s/{ver}/" route. files serves the tree with
// request paths relative to it (the handler /static/ uses after its
// StripPrefix). Only a request for the current version is cacheable forever:
// a page from before a deploy can still ask for its old version, and gets
// today's bytes as no-cache, which is what /static/ would have given it.
func Versioned(ver string, files http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got := r.PathValue("ver")
		if got == ver {
			w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
		} else {
			w.Header().Set("Cache-Control", "no-cache")
		}
		r2 := new(http.Request)
		*r2 = *r
		u := *r.URL
		u.Path = strings.TrimPrefix(r.URL.Path, "/s/"+got+"/")
		u.RawPath = ""
		r2.URL = &u
		files.ServeHTTP(w, r2)
	})
}

var moduleSrc = regexp.MustCompile(`<script type="module" src="(/static/[^"]+)"`)

// ImportMap returns page with an import map placed just before its first
// module script, mapping "/static/" to the versioned copy. The page's own
// module entry files, and any extra prefixes in keep (paths served by some
// other handler, like the messenger's custom apps), map to themselves. A
// page with no module script is returned unchanged.
func ImportMap(page, ver, nonce string, keep ...string) string {
	at := strings.Index(page, `<script type="module"`)
	if at < 0 || ver == "" {
		return page
	}
	imports := map[string]string{"/static/": VersionedPrefix(ver)}
	for _, m := range moduleSrc.FindAllStringSubmatch(page, -1) {
		imports[m[1]] = m[1]
	}
	for _, k := range keep {
		imports[k] = k
	}
	b, _ := json.Marshal(map[string]any{"imports": imports}) // map[string]string never fails
	tag := `<script type="importmap" nonce="` + nonce + `">` + string(b) + "</script>\n"
	return page[:at] + tag + page[at:]
}
