package main

import (
	"embed"
	"encoding/json"
	"flag"
	"io/fs"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
)

//go:embed web/pages/*.html web/static/*
var webFS embed.FS

type Server struct {
	db    *DB
	hub   *Hub
	pages map[string][]byte
}

func main() {
	addr := flag.String("addr", envOr("ADDR", ":1747"), "listen address (env: ADDR)")
	dbPath := flag.String("db", envOr("LCHAT_DB", "lchat.db"), "path to SQLite database file (env: LCHAT_DB)")
	resetAdmin := flag.Bool("reset-admin", false, "generate a new admin token and print its link")
	flag.Parse()

	db, err := openDB(*dbPath)
	if err != nil {
		log.Fatalf("open db: %v", err)
	}

	// Admin token: LCHAT_ADMIN_TOKEN env wins; otherwise generate one on first run.
	// NB: LCHAT_-prefixed on purpose — some platforms (e.g. Miren) auto-provision
	// a secret for a bare "ADMIN_TOKEN" and silently override your value.
	// TrimSpace guards against env-injection paths that add surrounding whitespace.
	if tok, err := db.ensureAdminToken(strings.TrimSpace(os.Getenv("LCHAT_ADMIN_TOKEN"))); err != nil {
		log.Fatalf("admin token: %v", err)
	} else if tok != "" {
		printAdminLink(*addr, tok)
	}
	if *resetAdmin {
		tok, err := db.resetAdminToken()
		if err != nil {
			log.Fatalf("reset admin token: %v", err)
		}
		printAdminLink(*addr, tok)
	}

	pages, err := loadPages()
	if err != nil {
		log.Fatalf("load pages: %v", err)
	}
	hub := newHub()
	go hub.run()
	s := &Server{db: db, hub: hub, pages: pages}

	staticFS, err := fs.Sub(webFS, "web/static")
	if err != nil {
		log.Fatalf("static fs: %v", err)
	}

	mux := http.NewServeMux()
	// Pages
	mux.HandleFunc("GET /", s.servePage("index.html"))
	mux.HandleFunc("GET /admin", s.servePage("admin.html"))
	mux.HandleFunc("GET /join/{token}", s.servePage("join.html"))
	mux.Handle("GET /static/", http.StripPrefix("/static/", http.FileServer(http.FS(staticFS))))

	// Chat API (transport auth via invite token; never sees plaintext)
	mux.HandleFunc("GET /api/messages", s.getMessages)
	mux.HandleFunc("GET /ws", s.handleWS)

	// Invite lifecycle (used by the join page)
	mux.HandleFunc("GET /api/invite/{token}", s.getInvite)
	mux.HandleFunc("POST /api/invite/{token}/claim", s.claimInvite)

	// Admin API (requires admin token)
	mux.HandleFunc("POST /api/admin/invites", s.createInvite)
	mux.HandleFunc("GET /api/admin/invites", s.listInvites)
	mux.HandleFunc("POST /api/admin/invites/{token}/revoke", s.revokeInvite)

	log.Printf("lchat listening on %s (db: %s)", *addr, *dbPath)
	if err := http.ListenAndServe(*addr, mux); err != nil {
		log.Fatal(err)
	}
}

// ---- pages --------------------------------------------------------------

func loadPages() (map[string][]byte, error) {
	pages := map[string][]byte{}
	for _, name := range []string{"index.html", "admin.html", "join.html"} {
		b, err := webFS.ReadFile("web/pages/" + name)
		if err != nil {
			return nil, err
		}
		pages[name] = b
	}
	return pages, nil
}

func (s *Server) servePage(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		// "GET /" matches everything; only the exact root serves the chat page.
		if name == "index.html" && r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(s.pages[name])
	}
}

// ---- chat API -----------------------------------------------------------

func (s *Server) getMessages(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	exists, revoked, err := s.db.inviteStatus(token)
	if err != nil || !exists || revoked {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	after, _ := strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
	msgs, err := s.db.messagesAfter(after, 200)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"messages": msgs})
}

// ---- invite (join flow) -------------------------------------------------

func (s *Server) getInvite(w http.ResponseWriter, r *http.Request) {
	token := r.PathValue("token")
	exists, revoked, err := s.db.inviteStatus(token)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": exists && !revoked, "revoked": revoked})
}

func (s *Server) claimInvite(w http.ResponseWriter, r *http.Request) {
	token := r.PathValue("token")
	exists, revoked, err := s.db.inviteStatus(token)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	if !exists || revoked {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	if err := s.db.claimInvite(token); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---- admin API ----------------------------------------------------------

func (s *Server) requireAdmin(w http.ResponseWriter, r *http.Request) bool {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if strings.HasPrefix(h, p) && s.db.checkAdmin(strings.TrimSpace(strings.TrimPrefix(h, p))) {
		return true
	}
	httpError(w, http.StatusUnauthorized, "admin auth required")
	return false
}

func (s *Server) createInvite(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	var body struct {
		Label string `json:"label"`
	}
	json.NewDecoder(r.Body).Decode(&body)
	inv, err := s.db.createInvite(strings.TrimSpace(body.Label))
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, inv)
}

func (s *Server) listInvites(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	invites, err := s.db.listInvites()
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"invites": invites})
}

func (s *Server) revokeInvite(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	if err := s.db.revokeInvite(r.PathValue("token")); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---- helpers ------------------------------------------------------------

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func httpError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{"error": msg})
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func printAdminLink(addr, token string) {
	host := addr
	if strings.HasPrefix(host, ":") {
		host = "localhost" + host
	}
	log.Printf("\n\n  Admin link (open once, keep it secret):\n  http://%s/admin#token=%s\n\n", host, token)
}
