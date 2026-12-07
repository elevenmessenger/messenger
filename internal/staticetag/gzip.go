package staticetag

// 🤖 Compressed static files. The chat page pulls about 90 modules (~3 MB of
// JS and CSS); gzip makes that roughly a quarter. Carloku's edge already
// compresses on the way out, but nothing else in front of this server does:
// the old router fleet, the dev router and a self-hoster's bare binary all
// sent every file uncompressed. So the handler compresses each text file
// once, on its first request, keeps the result in memory (the embed.FS never
// changes while the process runs) and serves that to any client that
// accepts gzip. An edge that sees Content-Encoding already set passes the
// body through rather than compressing it again.

import (
	"bytes"
	"compress/gzip"
	"io/fs"
	"net/http"
	"path"
	"strings"
	"time"
)

// minGzip: below about a kilobyte the gzip header and the extra Vary make
// compressing a wash.
const minGzip = 1024

// compressible lists the text types worth gzipping. Images and fonts in
// web/static are already compressed formats.
var compressible = map[string]bool{
	".js": true, ".mjs": true, ".css": true, ".html": true, ".svg": true,
	".json": true, ".webmanifest": true, ".md": true, ".txt": true, ".map": true,
}

// entry is what Handler remembers about one path: the plain file's ETag and,
// for a compressible file, its gzipped bytes and their own ETag.
type entry struct {
	tag   string
	gzip  []byte
	gzTag string
	name  string // for ServeContent's Content-Type lookup
}

func newEntry(fsys fs.FS, name string) *entry {
	e := &entry{name: name}
	if name == "" {
		return e // the directory root
	}
	b, err := fs.ReadFile(fsys, name)
	if err != nil {
		return e // missing, or a directory: let the file server answer
	}
	e.tag = tagOf(b)
	// The file server answers ".../index.html" with a redirect; leave those
	// to it rather than serving the body here.
	if len(b) < minGzip || !compressible[strings.ToLower(path.Ext(name))] || path.Base(name) == "index.html" {
		return e
	}
	var buf bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&buf, gzip.BestCompression)
	zw.Write(b)
	zw.Close()
	if buf.Len() >= len(b) {
		return e
	}
	e.gzip = buf.Bytes()
	// A different tag from the plain file's: the two bodies differ, and a
	// cache must never answer a gzip revalidation with the plain bytes.
	e.gzTag = strings.TrimSuffix(e.tag, `"`) + `-gz"`
	return e
}

func (e *entry) serveGzip(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Content-Encoding", "gzip")
	h.Set("ETag", e.gzTag)
	// ServeContent picks Content-Type from the name's extension, handles
	// If-None-Match (weakly, so an edge's W/ still matches) and HEAD.
	http.ServeContent(w, r, e.name, time.Time{}, bytes.NewReader(e.gzip))
}

// acceptsGzip reports whether the request's Accept-Encoding allows gzip.
// A "gzip;q=0" is a refusal.
func acceptsGzip(r *http.Request) bool {
	for _, part := range strings.Split(r.Header.Get("Accept-Encoding"), ",") {
		coding, params, _ := strings.Cut(strings.TrimSpace(part), ";")
		if !strings.EqualFold(strings.TrimSpace(coding), "gzip") && strings.TrimSpace(coding) != "*" {
			continue
		}
		q := strings.ReplaceAll(strings.TrimSpace(params), " ", "")
		return q != "q=0" && q != "q=0.0" && q != "q=0.00" && q != "q=0.000"
	}
	return false
}
