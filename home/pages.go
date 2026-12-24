// 🤖 The home server's pages: the HTML entry points, the well-known files
// and the static guide, each with its CSP, plus the headers every response
// carries. Split out of main.go so the routes stay readable there.

package main

import "net/http"

// securityHeaders adds defense-in-depth headers to every response (mirrors the
// messenger's). The blob download gets nosniff like any other response here.
func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Strict-Transport-Security", "max-age=31536000")
		next.ServeHTTP(w, r)
	})
}

// serveSpaceInvitePage serves the ordinary home page at /s/<code>; home.js
// reads the code from the path (spaceinvite.go has the design).
func (s *Server) serveSpaceInvitePage(w http.ResponseWriter, r *http.Request) {
	s.renderPage(w, r)
}

func (s *Server) servePage(w http.ResponseWriter, r *http.Request) {
	// "GET /" matches everything; only the exact root serves the page.
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	s.renderPage(w, r)
}

// renderPage writes the home page with its CSP — shared by / and /s/<code>.
func (s *Server) renderPage(w http.ResponseWriter, r *http.Request) {
	// The page's one inline script — the pre-paint boot gate — is allowed by
	// its content hash (pageHashes, computed from the served bytes at boot).
	// connect-src admits https: beyond 'self' for exactly two client-side
	// moves: the last-admin check asks a saved space's own /api/me before
	// allowing "Delete your access" (home.js checkSoleAdmin), and the list asks
	// a space saved without a name for it (homespacenames.js). Space hosts are
	// dynamic, so they can't be allowlisted by name — and the fetch happening
	// in the browser is the point: this server stays blind to which spaces a
	// user holds.
	w.Header().Set("Content-Security-Policy",
		"default-src 'self'; script-src 'self'"+s.pageHashes+"; style-src 'self' 'unsafe-inline'; "+
			"img-src 'self' data:; connect-src 'self' https:; "+
			"object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
	w.Header().Set("Cache-Control", "no-cache") // pages must never outlive a deploy
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Write(s.page)
}

// serveAASA publishes the Apple app-site-association so the native Eleven apps
// can bind passkeys to this relying party (the `webcredentials` service). Only
// team+bundle ids appear — nothing user-identifying, consistent with this
// server's content-blind posture. Served at the exact well-known path Apple
// fetches, as application/json with no auth.
func (s *Server) serveAASA(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Write([]byte(`{"webcredentials":{"apps":[` +
		`"J5NDF5PCD8.com.elevenmessenger.messenger",` +
		`"J5NDF5PCD8.com.elevenmessenger.messenger.mac"]}}`))
}

// serveEnroll serves the enrolment page. No inline scripts. 🤖 connect-src
// admits https: for one move: when a space is saved over a different key, the
// browser asks that space whether the saved one still works (twokeys.js). This
// server can't name the space here, because the address rides in the fragment,
// and it stays blind to it. So the page narrows this to that one origin itself,
// before it does anything else (limitConnections).
func (s *Server) serveEnroll(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Security-Policy",
		"default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "+
			"img-src 'self' data:; connect-src 'self' https:; "+
			"object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
	w.Header().Set("Cache-Control", "no-cache") // pages must never outlive a deploy
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Write(s.enrollPage)
}

// serveRestore serves the restore page (same CSP as the others).
func (s *Server) serveRestore(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Security-Policy",
		"default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "+
			"img-src 'self' data:; connect-src 'self'; "+
			"object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
	w.Header().Set("Cache-Control", "no-cache") // pages must never outlive a deploy
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Write(s.restorePage)
}

// serveServiceWorker serves the home page's service worker (home-sw.js) at
// the origin root, so its scope is "/" — it only shows the approval banner
// and opens the approve view (approvalpush.go). Never cached: it must not
// outlive a deploy.
func (s *Server) serveServiceWorker(w http.ResponseWriter, r *http.Request) {
	b, err := webFS.ReadFile("web/static/home-sw.js")
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; img-src 'self'")
	w.Write(b)
}

// serveInfrastructure answers /infrastructure/* from an on-disk directory
// (infrastructureDir), or 404 if unconfigured. A strict, same-origin-only
// CSP: the guide's pages carry no inline scripts/styles and make no outside
// requests (unlike "/", which allows connect-src https: for one client-side
// admin check), so this can be tighter than the rest of the site. Never
// cached — like the embedded pages, the guide must never outlive a deploy.
func (s *Server) serveInfrastructure(w http.ResponseWriter, r *http.Request) {
	if s.infrastructureDir == "" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Content-Security-Policy",
		"default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; "+
			"object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
	http.StripPrefix("/infrastructure/", http.FileServer(http.Dir(s.infrastructureDir))).ServeHTTP(w, r)
}
