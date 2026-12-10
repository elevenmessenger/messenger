// 🤖 Versioned static URLs: cache modules forever, still deploy instantly.
//
// Why: /static/* is "no-cache", so every page load asks the server "still
// this?" for every module, and the chat page imports 88 of them three levels
// deep. Each answer is a bodiless 304, but they arrive one level at a time,
// so a returning member waited about three round trips before the app ran
// (~840 ms of an ~840 ms warm load at 150 ms latency).
//
// The fix keeps the page's source untouched. The server serves the same
// files a second time under a versioned prefix (/s/<version>/ on the
// messenger, /v/<version>/ on home) with "immutable" caching, and injects an
// import map that sends every "/static/…" import there. The version is a
// hash of every file in the tree (the messenger's frontendVersion, home's
// TreeHash), so a deploy that changes any file changes every module URL, and
// the browser can never mix an old module with a new one. Pages themselves
// stay no-cache, so a deploy still takes effect on the next load.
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
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io/fs"
	"net/http"
	"regexp"
	"strings"
)

// TreeHash hashes every file's path and bytes in fsys, in lexical order, to
// a short version: any change to any file changes it. (The messenger uses
// its own frontendVersion, which also covers its pages; home uses this.)
func TreeHash(fsys fs.FS) (string, error) {
	h := sha256.New()
	err := fs.WalkDir(fsys, ".", func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		b, err := fs.ReadFile(fsys, p)
		if err != nil {
			return err
		}
		sum := sha256.Sum256(b)
		h.Write([]byte(p))
		h.Write([]byte{0})
		h.Write(sum[:])
		return nil
	})
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)[:6]), nil
}

// Versioned serves the "GET <root>{ver}/" route, root being a prefix like
// "/s/" (the messenger) or "/v/" (home, whose /s/ is taken). files serves
// the tree with request paths relative to it (the handler /static/ uses
// after its StripPrefix). Only a request for the current version is
// cacheable forever: a page from before a deploy can still ask for its old
// version, and gets today's bytes as no-cache, which is what /static/ would
// have given it.
func Versioned(root, ver string, files http.Handler) http.Handler {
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
		u.Path = strings.TrimPrefix(r.URL.Path, root+got+"/")
		u.RawPath = ""
		r2.URL = &u
		files.ServeHTTP(w, r2)
	})
}

var (
	moduleSrc   = regexp.MustCompile(`<script type="module" src="(/static/[^"]+)"`)
	preloadHref = regexp.MustCompile(`<link rel="modulepreload" href="/static/([^"]+)"`)
)

// ImportMap returns page with an import map mapping "/static/" to target
// (the versioned prefix, like "/s/<ver>/"), placed before the page's first
// module script or modulepreload link. The page's own module entry files,
// and any extra prefixes in keep (paths served by some other handler, like
// the messenger's custom apps), map to themselves. modulepreload hrefs are
// URLs, not import specifiers, so the map doesn't reach them: they are
// rewritten to target here, or the browser would fetch each module twice
// (an entry's own preload keeps its /static/ href, for the same reason).
// nonce, when set, goes on the map's script tag; a page that allows inline
// scripts by hash instead hashes the returned page. A page with no module
// script, or an empty target, is returned unchanged.
func ImportMap(page, target, nonce string, keep ...string) string {
	at := strings.Index(page, `<script type="module"`)
	if at < 0 || target == "" {
		return page
	}
	if p := strings.Index(page, `<link rel="modulepreload"`); p >= 0 && p < at {
		at = p
	}
	imports := map[string]string{"/static/": target}
	for _, m := range moduleSrc.FindAllStringSubmatch(page, -1) {
		imports[m[1]] = m[1]
	}
	for _, k := range keep {
		imports[k] = k
	}
	b, _ := json.Marshal(map[string]any{"imports": imports}) // map[string]string never fails
	open := `<script type="importmap">`
	if nonce != "" {
		open = `<script type="importmap" nonce="` + nonce + `">`
	}
	head, rest := page[:at], page[at:]
	rest = preloadHref.ReplaceAllStringFunc(rest, func(tag string) string {
		p := "/static/" + preloadHref.FindStringSubmatch(tag)[1]
		if imports[p] == p {
			return tag // an entry stays where its <script src> loads it
		}
		return `<link rel="modulepreload" href="` + target + p[len("/static/"):] + `"`
	})
	return head + open + string(b) + "</script>\n" + rest
}
