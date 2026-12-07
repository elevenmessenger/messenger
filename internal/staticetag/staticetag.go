// 🤖 Package staticetag gives embedded static files a content-hash ETag.
//
// Why: the messenger and home servers serve /static/* with
// "Cache-Control: no-cache" so a deploy takes effect without a hard reload.
// no-cache means "revalidate before reuse", but files from an embed.FS have
// no modification time and the file server sends no ETag, so there was
// nothing to revalidate against: every page load downloaded every script in
// full (about 600 KB uncompressed on the home page alone). With a
// content-hash ETag the browser asks "still this?" and gets a bodiless 304
// unless a deploy actually changed the file, which keeps the deploy
// guarantee.
//
// The hash is of the file's bytes, computed once per path on first request
// (an embed.FS never changes while the process runs). net/http's
// ServeContent already answers If-None-Match from the ETag header the
// handler sets, using weak comparison, so it still matches when a gzipping
// edge proxy weakens the tag to W/"…".
package staticetag

import (
	"crypto/sha256"
	"encoding/hex"
	"io/fs"
	"net/http"
	"path"
	"strings"
	"sync"
)

// NoCache makes browsers revalidate before reusing a response, so a deploy
// takes effect without a hard reload. Paired with Handler's ETag, the
// revalidation is a bodiless 304 unless the file actually changed.
func NoCache(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-cache")
		next.ServeHTTP(w, r)
	})
}

// Handler sets an ETag for the file the request names in fsys, then calls
// next (normally http.FileServer(http.FS(fsys))). The request path is
// interpreted the way the file server will: relative to fsys, after any
// http.StripPrefix. Directories and missing files get no ETag.
func Handler(fsys fs.FS, next http.Handler) http.Handler {
	var files sync.Map // cleaned path → *entry
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		name := strings.TrimPrefix(path.Clean("/"+r.URL.Path), "/")
		v, ok := files.Load(name)
		if !ok {
			v, _ = files.LoadOrStore(name, newEntry(fsys, name))
		}
		e := v.(*entry)
		if e.gzip != nil {
			// Caches must key on Accept-Encoding whichever form they get.
			w.Header().Add("Vary", "Accept-Encoding")
			if acceptsGzip(r) {
				e.serveGzip(w, r)
				return
			}
		}
		if e.tag != "" {
			w.Header().Set("ETag", e.tag)
		}
		next.ServeHTTP(w, r)
	})
}

// tagOf is the content-hash ETag for a file's bytes.
func tagOf(b []byte) string {
	sum := sha256.Sum256(b)
	return `"` + hex.EncodeToString(sum[:12]) + `"`
}
