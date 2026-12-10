package messenger

// 🤖 The static file routes: /static/ (revalidated on every use), its
// immutable twin /s/<frontend version>/, and the custom-app modules.
// Split out of server.go's handler() so the versioned-URL scheme sits in one
// place with the page rewrite that points at it.

import (
	"io/fs"
	"net/http"

	"lchat/internal/staticetag"
)

func (s *Server) mountStatic(mux *http.ServeMux, staticFS fs.FS) {
	files := staticetag.Handler(staticFS, http.FileServer(http.FS(staticFS)))
	mux.Handle("GET /static/", staticetag.NoCache(http.StripPrefix("/static/", files)))
	// The same files again under /s/<frontend version>/, cached forever: the
	// pages' import map (withImportMap) sends every "/static/…" module import
	// here, so a returning member's browser stops revalidating ~90 modules on
	// every load (internal/staticetag/versioned.go).
	mux.Handle("GET /s/{ver}/", staticetag.Versioned("/s/", s.version, files))
	// Custom (sideloaded) mini-apps. Deliberately one segment below /static/ so a
	// custom app's relative `import "../apps.js"` resolves to /static/apps.js —
	// same imports as a compiled-in app. See customapps.go for the trust model.
	mux.Handle("GET /static/apps-custom/{name}", staticetag.NoCache(http.HandlerFunc(s.serveCustomApp)))
}

// withImportMap adds the import map that sends the page's "/static/…"
// module imports to the versioned copy. Custom apps are served by their own
// handler, so they keep their unversioned URL; the map points them at
// themselves.
func (s *Server) withImportMap(page, nonce string) string {
	if s.version == "" {
		return page
	}
	return staticetag.ImportMap(page, "/s/"+s.version+"/", nonce, "/static/apps-custom/")
}
