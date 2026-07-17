package main

// 🤖 Jelly on the Eleven foundation: a single static Go binary, one SQLite
// database per team, one process per team behind the subdomain router. This
// file mirrors Eleven's main.go shape — subcommand dispatch in main(), all
// routes wired in Server.handler() so tests drive the real router via
// httptest, pages served with placeholder substitution, env contract
// JELLY_ADMIN_TOKEN / JELLY_DB / ADDR (the prefix is deliberate: a bare
// ADMIN_TOKEN can be auto-provisioned by a platform).

import (
	"crypto/subtle"
	"database/sql"
	"embed"
	"encoding/json"
	"flag"
	"fmt"
	"html"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

//go:embed web/pages/*.html web/static/*
var webFS embed.FS

type Server struct {
	db             *sql.DB
	pages          map[string][]byte
	adminTokenHash string
	postmarkToken  string // outbound relay credential; empty = store-only mode
	baseHost       string // this team's host, e.g. acme-tools.letsjelly.com
	devLoginsPath  string // set only under JELLY_DEV_LOGINS=1: the demo's one-click login file

	// Undo-send: replies waiting out their undo window (in memory only; see
	// send.go — the draft survives on the server until a send succeeds).
	pendMu     sync.Mutex
	pending    map[int64]*pendingSend
	pendingSeq atomic.Int64

	// Password-lookup rate limiting (team.go handlePasswordLookup).
	pwMu   sync.Mutex
	pwHits map[string][]int64

	// Server-key mode: the team private key, from JELLY_TEAM_KEY (env, never
	// a DB column). nil = sealed mode, the server cannot read content.
	teamPriv []byte

	// Server-side search cache: sealed blob → extracted plaintext. Blobs are
	// immutable once written, so entries never invalidate; cap + reset keeps
	// it bounded (search.go).
	openMu    sync.Mutex
	openCache map[string]string
}

// devLoginsFile is written by `jelly demo` and served (dev-gated) by
// handleDevLogins — the Rails app's sessions/_dev_logins affordance.
type devLoginsFile struct {
	Team   string     `json:"team"`
	Logins []devLogin `json:"logins"`
}

type devLogin struct {
	Name     string `json:"name"`
	Email    string `json:"email"`
	Role     string `json:"role"`
	Fragment string `json:"fragment"` // memberToken.teamPriv — what /signin# expects
}

// Canned material for the dev deliver-an-email button.
var devSenders = []emailAddr{
	{Email: "gene.parmesan@detectives.test", Name: "Gene Parmesan"},
	{Email: "lucille2@balboa-towers.test", Name: "Lucille Austero"},
	{Email: "sitwell@sitwellenterprises.test", Name: "Stan Sitwell"},
	{Email: "annyong@milford-academy.test", Name: "Annyong Bluth"},
	{Email: "carl.weathers@stews.test", Name: "Carl Weathers"},
}

var devSubjects = []string{
	"Quick question about my order",
	"Banana stand availability?",
	"Invoice #%d overdue",
	"Following up on our call",
	"There's always money in the banana stand",
}

var devBodies = []string{
	"<p>Hi there,</p><p>Just checking in on this — any update on your side?</p><p>Thanks!</p>",
	"<p>Hello,</p><p>I tried the steps you suggested and I'm still seeing the same problem. Could someone take another look?</p>",
	"<p>Hey team,</p><p>Loving the product so far, but I have a question about billing. Who's the right person to talk to?</p>",
	"<p>Hi,</p><p>You can get a whole meal out of one of these things. Baby, you got a stew going!</p>",
}

// handleDevDeliver synthesizes an inbound email through the REAL pipeline —
// the dev "send me a test email" button. With a conversation_id it delivers a
// threaded reply (In-Reply-To the conversation's last message); without one,
// a fresh conversation from a canned sender. Dev-gated like the logins.
func (s *Server) handleDevDeliver(w http.ResponseWriter, r *http.Request, m *Member) {
	if s.devLoginsPath == "" {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	var req struct {
		ConversationID int64 `json:"conversation_id"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	n := int(time.Now().UnixNano())
	subject := devSubjects[n%len(devSubjects)]
	if strings.Contains(subject, "%d") {
		subject = fmt.Sprintf(subject, n%9000+1000)
	}
	var toAddr string
	s.db.QueryRow(`SELECT email FROM account_addresses ORDER BY id LIMIT 1`).Scan(&toAddr)
	e := &inboundEmail{
		MessageID: randomToken() + "@dev-deliver",
		From:      devSenders[n%len(devSenders)],
		To:        []emailAddr{{Email: firstNonEmpty(toAddr, "hello@"+s.baseHost)}},
		Subject:   subject,
		HTML:      devBodies[n%len(devBodies)],
		Date:      time.Now(),
	}
	if req.ConversationID != 0 {
		var lastMsgID string
		var contactID int64
		s.db.QueryRow(`SELECT message_id, COALESCE(contact_id,0) FROM messages
			WHERE conversation_id=? ORDER BY sent_at DESC, id DESC LIMIT 1`, req.ConversationID).Scan(&lastMsgID, &contactID)
		if lastMsgID == "" {
			http.Error(w, "conversation has no messages to reply to", http.StatusBadRequest)
			return
		}
		e.InReplyTo = lastMsgID
		e.Subject = "Re: (dev test reply)"
		e.HTML = "<p>Dev-delivered reply at " + time.Now().Format("15:04:05") + ".</p>" + devBodies[n%len(devBodies)]
		// Prefer replying as someone already on the thread.
		var email, nameSealed string
		if contactID != 0 {
			s.db.QueryRow(`SELECT email, name_sealed FROM contacts WHERE id=?`, contactID).Scan(&email, &nameSealed)
		} else {
			s.db.QueryRow(`SELECT ct.email FROM contacts ct JOIN messages ms ON ms.contact_id=ct.id
				WHERE ms.conversation_id=? LIMIT 1`, req.ConversationID).Scan(&email)
		}
		if email != "" {
			e.From = emailAddr{Email: email}
		}
	}
	convID, msgID, isNew, err := s.ingestInbound(e)
	if err != nil || msgID == 0 {
		http.Error(w, "ingest failed", http.StatusInternalServerError)
		return
	}
	writeJSON(w, map[string]any{"conversation_id": convID, "new": isNew})
}

// handleDevLogins hands the sign-in page its one-click member list. Enabled
// only when the process was started with JELLY_DEV_LOGINS=1 AND the demo
// wrote a logins file beside the DB; production teams have neither.
func (s *Server) handleDevLogins(w http.ResponseWriter, r *http.Request) {
	if s.devLoginsPath == "" {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	raw, err := os.ReadFile(s.devLoginsPath)
	if err != nil {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Write(raw)
}

func main() {
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "demo":
			runDemo(os.Args[2:])
			return
		case "add-team":
			runAddTeam(os.Args[2:])
			return
		case "router":
			runRouter(os.Args[2:])
			return
		case "support":
			runSupport(os.Args[2:])
			return
		case "version":
			fmt.Println(buildVersion)
			return
		case "help", "-h", "--help":
			fmt.Println(`jelly — team email, one sealed SQLite database per team

usage:
  jelly                 serve one team (env: JELLY_DB, JELLY_ADMIN_TOKEN, ADDR / JELLY_SOCKET)
  jelly demo            build a demo team from a Jelly demo-data JSON (--file, --db, --base-url)
  jelly add-team HOST   provision a team on this box (env file, DB, registry row, setup link)
  jelly router          subdomain router: proxies Host → per-team unix sockets (registry.db)
  jelly support         vendor support tooling (keygen / status / shares / open)
  jelly version         print build version`)
			return
		}
	}
	serve()
}

var buildVersion = "dev"

func serve() {
	fset := flag.NewFlagSet("serve", flag.ExitOnError)
	addr := fset.String("addr", envOr("ADDR", ":2318"), "listen address")
	socket := fset.String("socket", os.Getenv("JELLY_SOCKET"), "unix socket to serve on (router-fronted)")
	dbPath := fset.String("db", envOr("JELLY_DB", "jelly.db"), "sqlite database path")
	fset.Parse(os.Args[1:])

	db, err := openDB(*dbPath)
	if err != nil {
		log.Fatalf("open db: %v", err)
	}
	s := newServer(db)
	if os.Getenv("JELLY_DEV_LOGINS") == "1" {
		s.devLoginsPath = *dbPath + ".devlogins.json"
		log.Printf("dev logins ENABLED (%s) — never set JELLY_DEV_LOGINS on a real team", s.devLoginsPath)
	}

	ln, where, err := listen(*addr, *socket)
	if err != nil {
		log.Fatalf("listen: %v", err)
	}
	go s.runSnoozeWaker()
	log.Printf("jelly serving %s on %s (db %s)", s.teamName(), where, *dbPath)
	srv := &http.Server{Handler: s.handler(), ReadHeaderTimeout: 10 * time.Second}
	go srv.Serve(ln)

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	<-stop
	srv.Close()
}

func newServer(db *sql.DB) *Server {
	s := &Server{
		db:            db,
		pages:         loadPages(),
		postmarkToken: strings.TrimSpace(os.Getenv("POSTMARK_SERVER_TOKEN")),
		baseHost:      strings.TrimSpace(os.Getenv("JELLY_HOST")),
	}
	if t := strings.TrimSpace(os.Getenv("JELLY_ADMIN_TOKEN")); t != "" {
		s.adminTokenHash = hashToken(t)
	}
	// Server-key mode (docs/jelly-on-eleven.md "Server-key mode"): the team
	// private key in the ENVIRONMENT — the .env beside the database, never a
	// database column, so the file at rest stays ciphertext. When set, the
	// server can read content: sign-in is token-only (boot hands the key to
	// authenticated members) and /api/search answers server-side.
	if k := strings.TrimSpace(os.Getenv("JELLY_TEAM_KEY")); k != "" {
		if priv, err := b64urlDecode(k); err == nil {
			s.teamPriv = priv
		} else {
			log.Fatalf("JELLY_TEAM_KEY is not base64url PKCS#8: %v", err)
		}
	}
	if s.baseHost == "" {
		s.baseHost = s.getConfig("host")
	}
	return s
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// listen serves a unix socket when the router fronts this instance, TCP
// otherwise — Eleven's listen() shape.
func listen(addr, socket string) (net.Listener, string, error) {
	if socket != "" {
		os.Remove(socket)
		ln, err := net.Listen("unix", socket)
		if err != nil {
			return nil, "", err
		}
		os.Chmod(socket, 0o600)
		return ln, "unix:" + socket, nil
	}
	ln, err := net.Listen("tcp", addr)
	return ln, addr, err
}

func loadPages() map[string][]byte {
	pages := map[string][]byte{}
	entries, _ := fs.ReadDir(webFS, "web/pages")
	for _, e := range entries {
		b, err := fs.ReadFile(webFS, "web/pages/"+e.Name())
		if err == nil {
			pages[e.Name()] = b
		}
	}
	return pages
}

func (s *Server) teamName() string {
	if n := s.getConfig("team_name"); n != "" {
		return n
	}
	return "Jelly"
}

// ---- routing ----------------------------------------------------------------

func (s *Server) handler() http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("GET /{$}", s.servePage("app.html"))
	// Deep links — the app routes client-side (app.js parseRoute), but a pasted
	// URL has to land on the app first. Auth stays client-side too: the page is
	// public, the content behind it is not.
	mux.HandleFunc("GET /conversations/{id}", s.servePage("app.html"))
	for _, view := range []string{"inbox", "all", "sent", "snoozed", "archived", "spam", "trash", "activity"} {
		mux.HandleFunc("GET /"+view, s.servePage("app.html"))
	}
	mux.HandleFunc("GET /signin", s.servePage("signin.html"))
	mux.HandleFunc("GET /join/{token}", s.servePage("join.html"))
	mux.HandleFunc("GET /setup", s.servePage("join.html"))
	staticFS, _ := fs.Sub(webFS, "web/static")
	mux.Handle("GET /static/", noCache(http.StripPrefix("/static/", http.FileServer(http.FS(staticFS)))))

	// Unauthenticated: version probe (router health checks), join/setup claims.
	mux.HandleFunc("GET /api/version", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, map[string]string{"version": buildVersion})
	})
	mux.HandleFunc("POST /api/join", s.handleJoin)
	mux.HandleFunc("POST /api/setup", s.handleSetup)
	mux.HandleFunc("GET /api/join/{token}", s.handleJoinInfo)
	mux.HandleFunc("GET /api/dev/logins", s.handleDevLogins)
	// Password sign-in: unauthenticated by nature (it IS the sign-in); serves
	// only ciphertext the password unwraps in the browser.
	mux.HandleFunc("POST /api/signin/password", s.handlePasswordLookup)
	mux.HandleFunc("POST /api/dev/deliver", s.auth(s.handleDevDeliver))

	// The Postmark inbound webhook (its own token, in the URL).
	mux.HandleFunc("POST /api/inbound/postmark", s.handleInboundWebhook)

	// Member API.
	mux.HandleFunc("GET /api/boot", s.auth(s.handleBoot))
	mux.HandleFunc("GET /api/updates", s.auth(s.handleUpdates))
	mux.HandleFunc("GET /api/activity", s.auth(s.handleActivityFeed))
	mux.HandleFunc("GET /api/conversations", s.auth(s.handleConversations))
	mux.HandleFunc("POST /api/conversations", s.auth(s.handleCompose))
	mux.HandleFunc("GET /api/conversations/{id}", s.auth(s.handleConversation))
	mux.HandleFunc("POST /api/conversations/{id}/read", s.auth(s.handleRead))
	mux.HandleFunc("POST /api/conversations/{id}/snooze", s.auth(s.handleSnooze))
	mux.HandleFunc("GET /api/conversations/{id}/draft", s.auth(s.handleDraftGet))
	mux.HandleFunc("POST /api/conversations/{id}/draft", s.auth(s.handleDraftPut))
	mux.HandleFunc("POST /api/conversations/{id}/assign", s.auth(s.handleAssign))
	mux.HandleFunc("POST /api/conversations/{id}/ignore", s.auth(s.handleIgnore))
	mux.HandleFunc("POST /api/conversations/{id}/status", s.auth(s.handleStatus))
	mux.HandleFunc("POST /api/conversations/{id}/labels", s.auth(s.handleConversationLabel))
	mux.HandleFunc("POST /api/conversations/{id}/comments", s.auth(s.handleComment))
	mux.HandleFunc("POST /api/conversations/{id}/reply", s.auth(s.handleReply))
	mux.HandleFunc("POST /api/pending/{id}/unsend", s.auth(s.handleUnsend))
	mux.HandleFunc("POST /api/conversations/{id}/share-support", s.auth(s.handleSupportShareCreate))
	mux.HandleFunc("GET /api/conversations/{id}/shares", s.auth(s.handleSupportSharesList))
	mux.HandleFunc("DELETE /api/support/shares/{id}", s.auth(s.handleSupportShareRevoke))
	mux.HandleFunc("GET /api/attachments/{id}", s.auth(s.handleAttachment))
	mux.HandleFunc("GET /api/index-feed", s.auth(s.handleIndexFeed))
	mux.HandleFunc("GET /api/search", s.auth(s.handleServerSearch)) // server-key mode only (404 otherwise)

	mux.HandleFunc("POST /api/labels", s.auth(s.handleLabelCreate))
	mux.HandleFunc("POST /api/labels/{id}", s.auth(s.handleLabelUpdate))
	mux.HandleFunc("GET /api/rules", s.auth(s.handleRulesList))
	mux.HandleFunc("POST /api/rules", s.auth(s.handleRuleCreate))
	mux.HandleFunc("POST /api/rules/{id}", s.auth(s.handleRuleUpdate))
	mux.HandleFunc("DELETE /api/rules/{id}", s.auth(s.handleRuleDelete))
	mux.HandleFunc("POST /api/mailboxes", s.auth(s.handleMailboxCreate))
	mux.HandleFunc("POST /api/mailboxes/{id}", s.adminAuth(s.handleMailboxUpdate))
	mux.HandleFunc("POST /api/mailboxes/{id}/members", s.adminAuth(s.handleMailboxMember))
	mux.HandleFunc("POST /api/account-addresses", s.adminAuth(s.handleAccountAddressCreate))
	mux.HandleFunc("POST /api/account-addresses/{id}", s.adminAuth(s.handleAccountAddressUpdate))
	mux.HandleFunc("POST /api/profile", s.auth(s.handleProfileUpdate))
	mux.HandleFunc("POST /api/profile/password", s.auth(s.handlePasswordSet))
	mux.HandleFunc("POST /api/profile/avatar", s.auth(s.handleAvatarUpload))
	mux.HandleFunc("GET /api/avatars/{kind}/{id}", s.auth(s.handleAvatar))
	mux.HandleFunc("GET /api/settings", s.auth(s.handleSettingsGet))
	mux.HandleFunc("POST /api/settings", s.adminAuth(s.handleSettingsSet))
	mux.HandleFunc("GET /api/tokens", s.adminAuth(s.handleAPITokenList))
	mux.HandleFunc("POST /api/tokens", s.adminAuth(s.handleAPITokenCreate))
	mux.HandleFunc("DELETE /api/tokens/{id}", s.adminAuth(s.handleAPITokenRevoke))

	// Membership management (admin/owner members, or the env admin token).
	mux.HandleFunc("POST /api/invites", s.adminAuth(s.handleInviteCreate))
	mux.HandleFunc("GET /api/invites", s.adminAuth(s.handleInvitesList))
	mux.HandleFunc("DELETE /api/invites/{id}", s.adminAuth(s.handleInviteDelete))
	mux.HandleFunc("POST /api/members/{id}", s.adminAuth(s.handleMemberUpdate))

	// Gmail email setup: MX detection, OAuth connect, Pub/Sub inbound, status
	// (google.go — the Postmark-alternative relay + ingest pair).
	s.registerGoogleRoutes(mux)

	return securityHeaders(mux)
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		// unsafe-inline styles: decrypted email HTML renders in a sandboxed
		// iframe and real mail is wall-to-wall inline styles. Scripts stay
		// 'self'-only and the iframe is sandbox="" (no scripts at all).
		h.Set("Content-Security-Policy", "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'")
		next.ServeHTTP(w, r)
	})
}

func noCache(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-cache")
		next.ServeHTTP(w, r)
	})
}

func (s *Server) servePage(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		page := strings.ReplaceAll(string(s.pages[name]), "__TEAM_NAME__", html.EscapeString(s.teamName()))
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		w.Write([]byte(page))
	}
}

// ---- auth -------------------------------------------------------------------

func bearer(r *http.Request) string {
	if h := r.Header.Get("Authorization"); strings.HasPrefix(h, "Bearer ") {
		return strings.TrimSpace(h[len("Bearer "):])
	}
	return r.URL.Query().Get("token")
}

type authedHandler func(w http.ResponseWriter, r *http.Request, m *Member)

func (s *Server) auth(next authedHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		m, ok := s.memberByToken(bearer(r))
		if !ok {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		next(w, r, m)
	}
}

// adminAuth admits the env admin token (roster management only — never a
// decryption key, same posture as Eleven) or an admin/owner member.
func (s *Server) adminAuth(next authedHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		tok := bearer(r)
		if s.adminTokenHash != "" && subtle.ConstantTimeCompare([]byte(hashToken(tok)), []byte(s.adminTokenHash)) == 1 {
			next(w, r, &Member{ID: 0, Name: "Admin", Role: "owner", Active: true})
			return
		}
		if m, ok := s.memberByToken(tok); ok && (m.Role == "admin" || m.Role == "owner") {
			next(w, r, m)
			return
		}
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

func readJSON(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 10<<20)).Decode(v); err != nil {
		http.Error(w, "bad payload", http.StatusBadRequest)
		return false
	}
	return true
}

func pathID(r *http.Request) int64 {
	id, _ := strconv.ParseInt(r.PathValue("id"), 10, 64)
	return id
}

// ---- boot & polling -----------------------------------------------------------

type mailboxRow struct {
	ID        int64   `json:"id"`
	Name      string  `json:"name"`
	Slug      string  `json:"slug"`
	Default   bool    `json:"default"`
	MemberIDs []int64 `json:"member_ids"`
}

type labelRow struct {
	ID      int64  `json:"id"`
	Name    string `json:"name"`
	Color   string `json:"color"`
	Deleted bool   `json:"deleted,omitempty"`
}

func (s *Server) mailboxes() []mailboxRow {
	rows, _ := s.db.Query(`SELECT id,name,slug,is_default FROM mailboxes ORDER BY is_default DESC, name`)
	var out []mailboxRow
	if rows == nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var m mailboxRow
		var def int
		rows.Scan(&m.ID, &m.Name, &m.Slug, &def)
		m.Default = def == 1
		m.MemberIDs = []int64{}
		out = append(out, m)
	}
	members := groupIDs(s.db, `SELECT mailbox_id, member_id FROM mailbox_memberships`)
	for i := range out {
		if v := members[out[i].ID]; v != nil {
			out[i].MemberIDs = v
		}
	}
	return out
}

func (s *Server) labels(includeDeleted bool) []labelRow {
	q := `SELECT id,name,color,deleted FROM labels`
	if !includeDeleted {
		q += ` WHERE deleted=0`
	}
	rows, _ := s.db.Query(q + ` ORDER BY name COLLATE NOCASE`)
	var out []labelRow
	if rows == nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var l labelRow
		var del int
		rows.Scan(&l.ID, &l.Name, &l.Color, &del)
		l.Deleted = del == 1
		out = append(out, l)
	}
	return out
}

func (s *Server) handleBoot(w http.ResponseWriter, r *http.Request, m *Member) {
	type accountAddress struct {
		ID    int64  `json:"id"`
		Email string `json:"email"`
		Name  string `json:"name"`
	}
	var addrs []accountAddress
	rows, _ := s.db.Query(`SELECT id,email,name FROM account_addresses ORDER BY id`)
	if rows != nil {
		for rows.Next() {
			var a accountAddress
			rows.Scan(&a.ID, &a.Email, &a.Name)
			addrs = append(addrs, a)
		}
		rows.Close()
	}
	team := map[string]any{
		"name":        s.teamName(),
		"pub":         s.teamPub(),
		"host":        s.baseHost,
		"support_pub": s.getConfig("support_pub"),
	}
	// Server-key mode: authenticated members get the key from here instead
	// of a link fragment — sign-in is token-only, the server can read too.
	if s.teamPriv != nil {
		team["priv"] = b64url(s.teamPriv)
	}
	writeJSON(w, map[string]any{
		"team":              team,
		"me":                m,
		"members":           s.members(),
		"mailboxes":         s.mailboxes(),
		"labels":            s.labels(false),
		"account_addresses": addrs,
		"relay":             s.relayConfigured(),
		"dev":               s.devLoginsPath != "",
		"server_key":        s.teamPriv != nil,
		"seq":               s.changeSeq(),
	})
}

// handleUpdates tells a polling client what moved since its last seq: which
// conversations, and whether team structure (roster/labels/mailboxes/
// settings) changed — so an open, unrelated conversation never reloads.
func (s *Server) handleUpdates(w http.ResponseWriter, r *http.Request, m *Member) {
	since, _ := strconv.ParseInt(r.URL.Query().Get("since"), 10, 64)
	seq := since
	convs := []int64{}
	boot := false
	rows, err := s.db.Query(`SELECT seq, scope, COALESCE(conversation_id,0) FROM changes WHERE seq>? ORDER BY seq`, since)
	if err == nil {
		seen := map[int64]bool{}
		for rows.Next() {
			var sq, convID int64
			var scope string
			rows.Scan(&sq, &scope, &convID)
			seq = sq
			if scope == "boot" {
				boot = true
			} else if convID != 0 && !seen[convID] {
				seen[convID] = true
				convs = append(convs, convID)
			}
		}
		rows.Close()
	}
	writeJSON(w, map[string]any{"seq": seq, "conversations": convs, "boot": boot})
}

// handleActivityFeed is the team-wide activity view: every logged event
// across all conversations, newest first, with sealed subjects for display.
func (s *Server) handleActivityFeed(w http.ResponseWriter, r *http.Request, m *Member) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > 300 {
		limit = 100
	}
	before, _ := strconv.ParseInt(r.URL.Query().Get("before"), 10, 64)
	q := `SELECT id,conversation_id,kind,COALESCE(actor_member_id,0),COALESCE(object_id,0),meta,created_at FROM activities`
	args := []any{}
	if before > 0 {
		q += ` WHERE id<?`
		args = append(args, before)
	}
	q += ` ORDER BY id DESC LIMIT ?`
	args = append(args, limit)

	type feedRow struct {
		ID             int64           `json:"id"`
		ConversationID int64           `json:"conversation_id"`
		Kind           string          `json:"kind"`
		ActorID        int64           `json:"actor_id,omitempty"`
		ObjectID       int64           `json:"object_id,omitempty"`
		Meta           json.RawMessage `json:"meta"`
		CreatedAt      int64           `json:"created_at"`
	}
	out := []feedRow{}
	convIDs := map[int64]bool{}
	rows, err := s.db.Query(q, args...)
	if err != nil {
		http.Error(w, "query failed", http.StatusInternalServerError)
		return
	}
	for rows.Next() {
		var fr feedRow
		var meta string
		rows.Scan(&fr.ID, &fr.ConversationID, &fr.Kind, &fr.ActorID, &fr.ObjectID, &meta, &fr.CreatedAt)
		fr.Meta = json.RawMessage(meta)
		out = append(out, fr)
		convIDs[fr.ConversationID] = true
	}
	rows.Close()

	subjects := map[int64]string{}
	if len(convIDs) > 0 {
		ids := make([]any, 0, len(convIDs))
		ph := make([]string, 0, len(convIDs))
		for id := range convIDs {
			ids = append(ids, id)
			ph = append(ph, "?")
		}
		srows, _ := s.db.Query(`SELECT id, subject_sealed FROM conversations WHERE id IN (`+strings.Join(ph, ",")+`)`, ids...)
		if srows != nil {
			for srows.Next() {
				var id int64
				var sealed string
				srows.Scan(&id, &sealed)
				subjects[id] = sealed
			}
			srows.Close()
		}
	}
	writeJSON(w, map[string]any{"activities": out, "conversations": subjects})
}

// ---- conversations: list & detail --------------------------------------------

type conversationRow struct {
	ID                 int64       `json:"id"`
	Status             string      `json:"status"`
	SnoozedUntil       int64       `json:"snoozed_until,omitempty"`
	SubjectSealed      string      `json:"subject_sealed"`
	PreviewSealed      string      `json:"preview_sealed"`
	LastMessageAt      int64       `json:"last_message_at"`
	LastMessageInbound bool        `json:"last_message_inbound"`
	MessagesCount      int         `json:"messages_count"`
	CommentsCount      int         `json:"comments_count"`
	Contact            *contactRow `json:"contact,omitempty"`
	AssigneeIDs        []int64     `json:"assignee_ids"`
	LabelIDs           []int64     `json:"label_ids"`
	MailboxIDs         []int64     `json:"mailbox_ids"`
	IgnoredByMe        bool        `json:"ignored_by_me"`
	Unread             bool        `json:"unread"`
}

type contactRow struct {
	ID         int64  `json:"id"`
	Email      string `json:"email"`
	NameSealed string `json:"name_sealed,omitempty"`
}

func groupIDs(db *sql.DB, query string, args ...any) map[int64][]int64 {
	out := map[int64][]int64{}
	rows, err := db.Query(query, args...)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var k, v int64
		rows.Scan(&k, &v)
		out[k] = append(out[k], v)
	}
	return out
}

func (s *Server) handleConversations(w http.ResponseWriter, r *http.Request, m *Member) {
	q := r.URL.Query()
	where := []string{}
	args := []any{}
	switch view := q.Get("view"); view {
	case "", "inbox":
		where = append(where, `c.status='open'`)
	case "all":
		where = append(where, `c.status NOT IN ('trash','spam')`)
	case "archived", "spam", "trash", "snoozed":
		where = append(where, `c.status=?`)
		args = append(args, view)
	case "sent":
		where = append(where, `c.status NOT IN ('trash','spam') AND EXISTS (SELECT 1 FROM messages om WHERE om.conversation_id=c.id AND om.inbound=0)`)
	default:
		http.Error(w, "unknown view", http.StatusBadRequest)
		return
	}
	if lbl := q.Get("label"); lbl != "" {
		where = append(where, `EXISTS (SELECT 1 FROM conversation_labels cl WHERE cl.conversation_id=c.id AND cl.label_id=?)`)
		args = append(args, lbl)
	}
	if mb := q.Get("mailbox"); mb != "" {
		where = append(where, `EXISTS (SELECT 1 FROM conversation_mailboxes cm WHERE cm.conversation_id=c.id AND cm.mailbox_id=?)`)
		args = append(args, mb)
	} else if m.Role != "admin" && m.Role != "owner" {
		// Jelly's mailbox scoping: plain members see conversations in the
		// mailboxes they belong to.
		access := s.accessibleMailboxIDs(m)
		if len(access) == 0 {
			writeJSON(w, map[string]any{"conversations": []*conversationRow{}})
			return
		}
		ph := strings.TrimSuffix(strings.Repeat("?,", len(access)), ",")
		where = append(where, `EXISTS (SELECT 1 FROM conversation_mailboxes cm WHERE cm.conversation_id=c.id AND cm.mailbox_id IN (`+ph+`))`)
		for _, id := range access {
			args = append(args, id)
		}
	}

	rows, err := s.db.Query(`SELECT c.id, c.status, COALESCE(c.snoozed_until,0), c.subject_sealed, c.preview_sealed,
			COALESCE(c.last_message_at,c.created_at), c.last_message_inbound, c.messages_count,
			(SELECT COUNT(*) FROM comments cm WHERE cm.conversation_id=c.id),
			COALESCE((SELECT last_seen_at FROM reads rd WHERE rd.conversation_id=c.id AND rd.member_id=?),0),
			COALESCE((SELECT mi.contact_id FROM messages mi WHERE mi.conversation_id=c.id AND mi.inbound=1 ORDER BY mi.sent_at DESC LIMIT 1),0)
		FROM conversations c WHERE `+strings.Join(where, " AND ")+
		` ORDER BY COALESCE(c.last_message_at,c.created_at) DESC LIMIT 500`,
		append([]any{m.ID}, args...)...)
	if err != nil {
		http.Error(w, "query failed", http.StatusInternalServerError)
		return
	}
	defer rows.Close()

	var list []*conversationRow
	ids := []any{}
	contactIDs := map[int64]int64{} // conv id → contact id
	for rows.Next() {
		c := &conversationRow{AssigneeIDs: []int64{}, LabelIDs: []int64{}, MailboxIDs: []int64{}}
		var inbound int
		var seen int64
		var contactID int64
		rows.Scan(&c.ID, &c.Status, &c.SnoozedUntil, &c.SubjectSealed, &c.PreviewSealed, &c.LastMessageAt, &inbound,
			&c.MessagesCount, &c.CommentsCount, &seen, &contactID)
		c.LastMessageInbound = inbound == 1
		c.Unread = c.LastMessageAt > seen
		if contactID != 0 {
			contactIDs[c.ID] = contactID
		}
		list = append(list, c)
		ids = append(ids, c.ID)
	}
	if len(list) > 0 {
		ph := strings.TrimSuffix(strings.Repeat("?,", len(ids)), ",")
		assign := groupIDs(s.db, `SELECT conversation_id, member_id FROM assignments WHERE conversation_id IN (`+ph+`)`, ids...)
		labels := groupIDs(s.db, `SELECT conversation_id, label_id FROM conversation_labels WHERE conversation_id IN (`+ph+`)`, ids...)
		boxes := groupIDs(s.db, `SELECT conversation_id, mailbox_id FROM conversation_mailboxes WHERE conversation_id IN (`+ph+`)`, ids...)
		ignored := groupIDs(s.db, `SELECT conversation_id, member_id FROM ignores WHERE member_id=? AND conversation_id IN (`+ph+`)`, append([]any{m.ID}, ids...)...)
		contacts := map[int64]*contactRow{}
		crows, _ := s.db.Query(`SELECT id,email,name_sealed FROM contacts`)
		if crows != nil {
			for crows.Next() {
				var c contactRow
				crows.Scan(&c.ID, &c.Email, &c.NameSealed)
				contacts[c.ID] = &c
			}
			crows.Close()
		}
		for _, c := range list {
			if v := assign[c.ID]; v != nil {
				c.AssigneeIDs = v
			}
			if v := labels[c.ID]; v != nil {
				c.LabelIDs = v
			}
			if v := boxes[c.ID]; v != nil {
				c.MailboxIDs = v
			}
			c.IgnoredByMe = len(ignored[c.ID]) > 0
			if cid := contactIDs[c.ID]; cid != 0 {
				c.Contact = contacts[cid]
			}
		}
	}
	if list == nil {
		list = []*conversationRow{}
	}
	writeJSON(w, map[string]any{"conversations": list})
}

func (s *Server) conversationExists(id int64) bool {
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations WHERE id=?`, id).Scan(&n)
	return n > 0
}

func (s *Server) handleConversation(w http.ResponseWriter, r *http.Request, m *Member) {
	id := pathID(r)
	var conv struct {
		ID            int64  `json:"id"`
		Status        string `json:"status"`
		SnoozedUntil  int64  `json:"snoozed_until,omitempty"`
		SubjectSealed string `json:"subject_sealed"`
		CreatedAt     int64  `json:"created_at"`
	}
	err := s.db.QueryRow(`SELECT id,status,COALESCE(snoozed_until,0),subject_sealed,created_at FROM conversations WHERE id=?`, id).
		Scan(&conv.ID, &conv.Status, &conv.SnoozedUntil, &conv.SubjectSealed, &conv.CreatedAt)
	if err != nil {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}

	type msgRow struct {
		ID           int64  `json:"id"`
		Inbound      bool   `json:"inbound"`
		ContactID    int64  `json:"contact_id,omitempty"`
		MemberID     int64  `json:"member_id,omitempty"`
		Autoresponse bool   `json:"autoresponse,omitempty"`
		Sealed       string `json:"sealed"`
		SentAt       int64  `json:"sent_at"`
	}
	msgs := []msgRow{}
	rows, _ := s.db.Query(`SELECT id,inbound,COALESCE(contact_id,0),COALESCE(member_id,0),autoresponse,sealed,sent_at
		FROM messages WHERE conversation_id=? ORDER BY sent_at, id`, id)
	if rows != nil {
		for rows.Next() {
			var mr msgRow
			var inbound, auto int
			rows.Scan(&mr.ID, &inbound, &mr.ContactID, &mr.MemberID, &auto, &mr.Sealed, &mr.SentAt)
			mr.Inbound = inbound == 1
			mr.Autoresponse = auto == 1
			msgs = append(msgs, mr)
		}
		rows.Close()
	}

	type commentRow struct {
		ID        int64  `json:"id"`
		MemberID  int64  `json:"member_id"`
		Sealed    string `json:"sealed"`
		CreatedAt int64  `json:"created_at"`
	}
	comments := []commentRow{}
	rows, _ = s.db.Query(`SELECT id,member_id,sealed,created_at FROM comments WHERE conversation_id=? ORDER BY created_at, id`, id)
	if rows != nil {
		for rows.Next() {
			var cr commentRow
			rows.Scan(&cr.ID, &cr.MemberID, &cr.Sealed, &cr.CreatedAt)
			comments = append(comments, cr)
		}
		rows.Close()
	}

	type activityRow struct {
		ID        int64           `json:"id"`
		Kind      string          `json:"kind"`
		ActorID   int64           `json:"actor_id,omitempty"`
		ObjectID  int64           `json:"object_id,omitempty"`
		Meta      json.RawMessage `json:"meta"`
		CreatedAt int64           `json:"created_at"`
	}
	acts := []activityRow{}
	rows, _ = s.db.Query(`SELECT id,kind,COALESCE(actor_member_id,0),COALESCE(object_id,0),meta,created_at
		FROM activities WHERE conversation_id=? ORDER BY created_at, id`, id)
	if rows != nil {
		for rows.Next() {
			var ar activityRow
			var meta string
			rows.Scan(&ar.ID, &ar.Kind, &ar.ActorID, &ar.ObjectID, &meta, &ar.CreatedAt)
			ar.Meta = json.RawMessage(meta)
			acts = append(acts, ar)
		}
		rows.Close()
	}

	// Contacts referenced by this conversation, for sender display.
	contacts := map[int64]contactRow{}
	rows, _ = s.db.Query(`SELECT DISTINCT ct.id, ct.email, ct.name_sealed FROM contacts ct
		JOIN messages ms ON ms.contact_id = ct.id WHERE ms.conversation_id=?`, id)
	if rows != nil {
		for rows.Next() {
			var c contactRow
			rows.Scan(&c.ID, &c.Email, &c.NameSealed)
			contacts[c.ID] = c
		}
		rows.Close()
	}

	writeJSON(w, map[string]any{
		"conversation": conv,
		"messages":     msgs,
		"comments":     comments,
		"activities":   acts,
		"contacts":     contacts,
	})
}

// ---- conversation actions -----------------------------------------------------

func (s *Server) handleRead(w http.ResponseWriter, r *http.Request, m *Member) {
	id := pathID(r)
	s.db.Exec(`INSERT INTO reads(conversation_id,member_id,last_seen_at) VALUES(?,?,?)
		ON CONFLICT(conversation_id,member_id) DO UPDATE SET last_seen_at=excluded.last_seen_at`, id, m.ID, now())
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleAssign(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		MemberID int64 `json:"member_id"`
		On       bool  `json:"on"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	if !s.conversationExists(id) {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	at := now()
	if req.On {
		res, err := s.db.Exec(`INSERT OR IGNORE INTO assignments(conversation_id,member_id,created_at) VALUES(?,?,?)`, id, req.MemberID, at)
		if err == nil {
			if n, _ := res.RowsAffected(); n > 0 {
				kind := "assigned"
				if req.MemberID == m.ID {
					kind = "claimed" // "I got this"
				}
				s.logActivity(id, kind, m.ID, req.MemberID, "", at)
				// Claiming also clears the claimer's ignore — it's theirs now.
				s.db.Exec(`DELETE FROM ignores WHERE conversation_id=? AND member_id=?`, id, req.MemberID)
			}
		}
	} else {
		res, _ := s.db.Exec(`DELETE FROM assignments WHERE conversation_id=? AND member_id=?`, id, req.MemberID)
		if n, _ := res.RowsAffected(); n > 0 {
			kind := "unassigned"
			if req.MemberID == m.ID {
				kind = "unclaimed"
			}
			s.logActivity(id, kind, m.ID, req.MemberID, "", at)
		}
	}
	s.bumpConv(id)
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleIgnore(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		On bool `json:"on"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	at := now()
	if req.On {
		s.db.Exec(`INSERT OR IGNORE INTO ignores(conversation_id,member_id,created_at) VALUES(?,?,?)`, id, m.ID, at)
		s.logActivity(id, "ignored", m.ID, 0, "", at)
		// Jelly marks ignored conversations read for the ignorer.
		s.db.Exec(`INSERT INTO reads(conversation_id,member_id,last_seen_at) VALUES(?,?,?)
			ON CONFLICT(conversation_id,member_id) DO UPDATE SET last_seen_at=excluded.last_seen_at`, id, m.ID, at)
	} else {
		s.db.Exec(`DELETE FROM ignores WHERE conversation_id=? AND member_id=?`, id, m.ID)
	}
	s.bumpConv(id)
	writeJSON(w, map[string]bool{"ok": true})
}

var validStatus = map[string]string{
	"open": "reopened", "archived": "archived", "trash": "trashed", "spam": "marked_spam",
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Status       string `json:"status"`
		BlockContact bool   `json:"block_contact"` // with status=spam: also block the sender
	}
	if !readJSON(w, r, &req) {
		return
	}
	kind, ok := validStatus[req.Status]
	if !ok {
		http.Error(w, "bad status", http.StatusBadRequest)
		return
	}
	id := pathID(r)
	at := now()
	res, _ := s.db.Exec(`UPDATE conversations SET status=?, status_changed_at=?, snoozed_until=NULL WHERE id=? AND status != ?`,
		req.Status, at, id, req.Status)
	if n, _ := res.RowsAffected(); n > 0 {
		s.logActivity(id, kind, m.ID, 0, "", at)
		if req.Status == "spam" && req.BlockContact {
			var contactID int64
			s.db.QueryRow(`SELECT contact_id FROM messages WHERE conversation_id=? AND inbound=1 ORDER BY sent_at DESC LIMIT 1`,
				id).Scan(&contactID)
			if contactID != 0 {
				s.db.Exec(`UPDATE contacts SET blocked=1 WHERE id=?`, contactID)
				s.logActivity(id, "contact_blocked", m.ID, contactID, "", at)
			}
		}
		s.bumpConv(id)
	}
	writeJSON(w, map[string]bool{"ok": true})
}

// handleSnooze parks a conversation until a member-chosen time; the waker
// reopens it (Jelly's snoozed status + ConversationSnooze).
func (s *Server) handleSnooze(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Until int64 `json:"until"` // epoch ms
	}
	if !readJSON(w, r, &req) {
		return
	}
	at := now()
	if req.Until <= at {
		http.Error(w, "snooze time must be in the future", http.StatusBadRequest)
		return
	}
	id := pathID(r)
	res, _ := s.db.Exec(`UPDATE conversations SET status='snoozed', snoozed_until=?, status_changed_at=? WHERE id=?`,
		req.Until, at, id)
	if n, _ := res.RowsAffected(); n > 0 {
		meta, _ := json.Marshal(map[string]int64{"until": req.Until})
		s.logActivity(id, "snoozed", m.ID, 0, string(meta), at)
		s.bumpConv(id)
	}
	writeJSON(w, map[string]bool{"ok": true})
}

// wakeSnoozed reopens every conversation whose snooze has lapsed; returns how
// many woke. Called by the sweep goroutine and directly by tests.
func (s *Server) wakeSnoozed() int {
	at := now()
	rows, err := s.db.Query(`SELECT id FROM conversations WHERE status='snoozed' AND snoozed_until IS NOT NULL AND snoozed_until<=?`, at)
	if err != nil {
		return 0
	}
	var ids []int64
	for rows.Next() {
		var id int64
		rows.Scan(&id)
		ids = append(ids, id)
	}
	rows.Close()
	for _, id := range ids {
		s.db.Exec(`UPDATE conversations SET status='open', snoozed_until=NULL, status_changed_at=? WHERE id=?`, at, id)
		s.logActivity(id, "unsnoozed", 0, 0, `{"cause":"timer"}`, at)
	}
	for _, id := range ids {
		s.bumpConv(id)
	}
	return len(ids)
}

func (s *Server) runSnoozeWaker() {
	s.wakeSnoozed() // catch up on anything that lapsed while stopped
	for range time.Tick(30 * time.Second) {
		s.wakeSnoozed()
	}
}

// ---- drafts: sealed in the browser, one per member per conversation ----------

func (s *Server) handleDraftGet(w http.ResponseWriter, r *http.Request, m *Member) {
	var sealed string
	var updatedAt int64
	s.db.QueryRow(`SELECT sealed, updated_at FROM drafts WHERE conversation_id=? AND member_id=?`,
		pathID(r), m.ID).Scan(&sealed, &updatedAt)
	writeJSON(w, map[string]any{"sealed": sealed, "updated_at": updatedAt})
}

func (s *Server) handleDraftPut(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Sealed string `json:"sealed"` // empty = discard
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	if req.Sealed == "" {
		s.db.Exec(`DELETE FROM drafts WHERE conversation_id=? AND member_id=?`, id, m.ID)
	} else {
		if !s.conversationExists(id) {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		s.db.Exec(`INSERT INTO drafts(conversation_id,member_id,sealed,updated_at) VALUES(?,?,?,?)
			ON CONFLICT(conversation_id,member_id) DO UPDATE SET sealed=excluded.sealed, updated_at=excluded.updated_at`,
			id, m.ID, req.Sealed, now())
	}
	// No bump: a draft is the one piece of state that's private to a member,
	// and autosave shouldn't make every other client refetch.
	writeJSON(w, map[string]bool{"ok": true})
}

// ---- team settings (autoresponder, spam threshold) -----------------------------

func (s *Server) handleSettingsGet(w http.ResponseWriter, r *http.Request, m *Member) {
	writeJSON(w, map[string]any{
		"team_name":             s.teamName(),
		"autoresponder_enabled": s.getConfig("autoresponder_enabled") == "1",
		"autoresponder_subject": s.getConfig("autoresponder_subject"),
		"autoresponder_body":    s.getConfig("autoresponder_body"),
		"spam_threshold":        s.spamThreshold(),
		"relay":                 s.relayConfigured(),
	})
}

func (s *Server) handleSettingsSet(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		TeamName             *string  `json:"team_name"`
		AutoresponderEnabled *bool    `json:"autoresponder_enabled"`
		AutoresponderSubject *string  `json:"autoresponder_subject"`
		AutoresponderBody    *string  `json:"autoresponder_body"`
		SpamThreshold        *float64 `json:"spam_threshold"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	if req.TeamName != nil && strings.TrimSpace(*req.TeamName) != "" {
		s.setConfig("team_name", strings.TrimSpace(*req.TeamName))
	}
	if req.AutoresponderEnabled != nil {
		v := "0"
		if *req.AutoresponderEnabled {
			v = "1"
		}
		s.setConfig("autoresponder_enabled", v)
	}
	if req.AutoresponderSubject != nil {
		s.setConfig("autoresponder_subject", strings.TrimSpace(*req.AutoresponderSubject))
	}
	if req.AutoresponderBody != nil {
		s.setConfig("autoresponder_body", strings.TrimSpace(*req.AutoresponderBody))
	}
	if req.SpamThreshold != nil && *req.SpamThreshold > 0 {
		s.setConfig("spam_threshold", strconv.FormatFloat(*req.SpamThreshold, 'f', -1, 64))
	}
	s.bump()
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleConversationLabel(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		LabelID int64 `json:"label_id"`
		On      bool  `json:"on"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	at := now()
	if req.On {
		res, _ := s.db.Exec(`INSERT OR IGNORE INTO conversation_labels(conversation_id,label_id) VALUES(?,?)`, id, req.LabelID)
		if n, _ := res.RowsAffected(); n > 0 {
			s.logActivity(id, "labeled", m.ID, req.LabelID, "", at)
		}
	} else {
		res, _ := s.db.Exec(`DELETE FROM conversation_labels WHERE conversation_id=? AND label_id=?`, id, req.LabelID)
		if n, _ := res.RowsAffected(); n > 0 {
			s.logActivity(id, "unlabeled", m.ID, req.LabelID, "", at)
		}
	}
	s.bumpConv(id)
	writeJSON(w, map[string]bool{"ok": true})
}

// handleComment stores an internal note. The body arrives already sealed —
// the client encrypts to the team public key before upload, so comment text
// never transits the server in plaintext (unlike email, which must).
func (s *Server) handleComment(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Sealed string `json:"sealed"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	if req.Sealed == "" {
		http.Error(w, "missing sealed body", http.StatusBadRequest)
		return
	}
	id := pathID(r)
	if !s.conversationExists(id) {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	at := now()
	s.db.Exec(`INSERT INTO comments(conversation_id,member_id,sealed,created_at) VALUES(?,?,?,?)`, id, m.ID, req.Sealed, at)
	s.logActivity(id, "comment_added", m.ID, 0, "", at)
	s.bumpConv(id)
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleAttachment(w http.ResponseWriter, r *http.Request, m *Member) {
	var sealed []byte
	err := s.db.QueryRow(`SELECT sealed_bytes FROM attachments WHERE id=?`, pathID(r)).Scan(&sealed)
	if err != nil {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	// Opaque ciphertext out; the client decrypts and names it (metadata lives
	// inside the owning message's sealed payload).
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Write(sealed)
}

// ---- labels / rules / mailboxes ------------------------------------------------

var labelColors = map[string]bool{}

func init() {
	// Jelly's Label::COLORS palette, kept verbatim so ingested demo data and
	// the UI swatches agree.
	for _, c := range []string{
		"gray", "cherry", "apricot", "pineapple", "gooseberry", "mint", "juniper",
		"blueberry", "huckleberry", "grape", "plum", "rhubarb", "strawberry",
	} {
		labelColors[c] = true
		labelColors[c+"-dark"] = true
	}
}

func (s *Server) handleLabelCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name  string `json:"name"`
		Color string `json:"color"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	req.Name = strings.TrimSpace(req.Name)
	if req.Name == "" {
		http.Error(w, "name required", http.StatusBadRequest)
		return
	}
	if !labelColors[req.Color] {
		req.Color = "gray"
	}
	res, err := s.db.Exec(`INSERT INTO labels(name,color) VALUES(?,?)`, req.Name, req.Color)
	if err != nil {
		http.Error(w, "create failed", http.StatusBadRequest)
		return
	}
	id, _ := res.LastInsertId()
	s.bump()
	writeJSON(w, map[string]int64{"id": id})
}

func (s *Server) handleLabelUpdate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name    *string `json:"name"`
		Color   *string `json:"color"`
		Deleted *bool   `json:"deleted"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	if req.Name != nil && strings.TrimSpace(*req.Name) != "" {
		s.db.Exec(`UPDATE labels SET name=? WHERE id=?`, strings.TrimSpace(*req.Name), id)
	}
	if req.Color != nil && labelColors[*req.Color] {
		s.db.Exec(`UPDATE labels SET color=? WHERE id=?`, *req.Color, id)
	}
	if req.Deleted != nil {
		del := 0
		if *req.Deleted {
			del = 1
		}
		s.db.Exec(`UPDATE labels SET deleted=? WHERE id=?`, del, id)
	}
	s.bump()
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleRulesList(w http.ResponseWriter, r *http.Request, m *Member) {
	rules := s.loadRules(false)
	if rules == nil {
		rules = []rule{}
	}
	writeJSON(w, map[string]any{"rules": rules})
}

type ruleReq struct {
	Description       string `json:"description"`
	ConditionOperator string `json:"condition_operator"`
	Active            *bool  `json:"active"`
	AddLabelID        int64  `json:"action_add_label_id"`
	MailboxID         int64  `json:"action_mailbox_id"`
	ReplaceDefault    bool   `json:"replace_default_mailbox"`
	AssignMemberID    int64  `json:"action_assign_member_id"`
	Archive           bool   `json:"action_archive"`
	MarkSpam          bool   `json:"action_mark_spam"`
	BlockContact      bool   `json:"block_contact"`
	ForwardTo         string `json:"forward_to"`
	Conditions        []struct {
		CriteriaType  string `json:"criteria_type"`
		CriteriaValue string `json:"criteria_value"`
		MatchMode     string `json:"match_mode"`
	} `json:"conditions"`
}

var validCriteria = map[string]bool{
	"from_address": true, "to_address": true, "cc_bcc_address": true, "any_address": true,
	"subject_contains": true, "body_contains": true, "anywhere_contains": true,
}

func (r *ruleReq) validate() string {
	if r.ConditionOperator != "any_conditions" {
		r.ConditionOperator = "all_conditions"
	}
	if len(r.Conditions) == 0 {
		return "a rule needs at least one condition"
	}
	for i := range r.Conditions {
		c := &r.Conditions[i]
		if !validCriteria[c.CriteriaType] {
			return "unknown condition type"
		}
		if c.MatchMode != "regex" {
			c.MatchMode = "contains"
		}
		if strings.TrimSpace(c.CriteriaValue) == "" {
			return "condition value required"
		}
	}
	r.ForwardTo = strings.TrimSpace(r.ForwardTo)
	if r.ForwardTo != "" && !strings.Contains(r.ForwardTo, "@") {
		return "forward address must be an email address"
	}
	if r.AddLabelID == 0 && r.MailboxID == 0 && r.AssignMemberID == 0 && !r.Archive && !r.MarkSpam && r.ForwardTo == "" {
		return "a rule needs at least one action"
	}
	return ""
}

func nz(id int64) any {
	if id == 0 {
		return nil
	}
	return id
}

func (s *Server) handleRuleCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req ruleReq
	if !readJSON(w, r, &req) {
		return
	}
	if msg := req.validate(); msg != "" {
		http.Error(w, msg, http.StatusBadRequest)
		return
	}
	res, err := s.db.Exec(`INSERT INTO rules(description,condition_operator,active,action_add_label_id,action_mailbox_id,
		replace_default_mailbox,action_assign_member_id,action_archive,action_mark_spam,block_contact,forward_to,created_at)
		VALUES(?,?,1,?,?,?,?,?,?,?,?,?)`,
		req.Description, req.ConditionOperator, nz(req.AddLabelID), nz(req.MailboxID), b2i(req.ReplaceDefault),
		nz(req.AssignMemberID), b2i(req.Archive), b2i(req.MarkSpam), b2i(req.BlockContact), req.ForwardTo, now())
	if err != nil {
		http.Error(w, "create failed", http.StatusBadRequest)
		return
	}
	id, _ := res.LastInsertId()
	for _, c := range req.Conditions {
		s.db.Exec(`INSERT INTO rule_conditions(rule_id,criteria_type,criteria_value,match_mode) VALUES(?,?,?,?)`,
			id, c.CriteriaType, strings.TrimSpace(c.CriteriaValue), c.MatchMode)
	}
	s.bump()
	writeJSON(w, map[string]int64{"id": id})
}

func (s *Server) handleRuleUpdate(w http.ResponseWriter, r *http.Request, m *Member) {
	id := pathID(r)
	var exists int
	s.db.QueryRow(`SELECT COUNT(*) FROM rules WHERE id=?`, id).Scan(&exists)
	if exists == 0 {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	var req ruleReq
	if !readJSON(w, r, &req) {
		return
	}
	if req.Active != nil && len(req.Conditions) == 0 {
		// Bare active-toggle.
		s.db.Exec(`UPDATE rules SET active=? WHERE id=?`, b2i(*req.Active), id)
		s.bump()
		writeJSON(w, map[string]bool{"ok": true})
		return
	}
	if msg := req.validate(); msg != "" {
		http.Error(w, msg, http.StatusBadRequest)
		return
	}
	active := 1
	if req.Active != nil {
		active = b2i(*req.Active)
	}
	s.db.Exec(`UPDATE rules SET description=?, condition_operator=?, active=?, action_add_label_id=?, action_mailbox_id=?,
		replace_default_mailbox=?, action_assign_member_id=?, action_archive=?, action_mark_spam=?, block_contact=?, forward_to=? WHERE id=?`,
		req.Description, req.ConditionOperator, active, nz(req.AddLabelID), nz(req.MailboxID), b2i(req.ReplaceDefault),
		nz(req.AssignMemberID), b2i(req.Archive), b2i(req.MarkSpam), b2i(req.BlockContact), req.ForwardTo, id)
	s.db.Exec(`DELETE FROM rule_conditions WHERE rule_id=?`, id)
	for _, c := range req.Conditions {
		s.db.Exec(`INSERT INTO rule_conditions(rule_id,criteria_type,criteria_value,match_mode) VALUES(?,?,?,?)`,
			id, c.CriteriaType, strings.TrimSpace(c.CriteriaValue), c.MatchMode)
	}
	s.bump()
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleRuleDelete(w http.ResponseWriter, r *http.Request, m *Member) {
	s.db.Exec(`DELETE FROM rules WHERE id=?`, pathID(r))
	s.bump()
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleMailboxCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name string `json:"name"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	req.Name = strings.TrimSpace(req.Name)
	if req.Name == "" {
		http.Error(w, "name required", http.StatusBadRequest)
		return
	}
	slug := slugify(req.Name)
	res, err := s.db.Exec(`INSERT INTO mailboxes(name,slug,is_default) VALUES(?,?,0)`, req.Name, slug)
	if err != nil {
		http.Error(w, "create failed (name taken?)", http.StatusBadRequest)
		return
	}
	id, _ := res.LastInsertId()
	s.bump()
	writeJSON(w, map[string]int64{"id": id})
}

func slugify(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		switch {
		case r >= 'a' && r <= 'z' || r >= '0' && r <= '9':
			b.WriteRune(r)
		case r == ' ' || r == '-' || r == '_':
			b.WriteRune('-')
		}
	}
	return strings.Trim(b.String(), "-")
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

// ---- membership: invites, joins, setup ---------------------------------------

func (s *Server) handleInviteCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Email string `json:"email"`
		Role  string `json:"role"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	if req.Role != "admin" {
		req.Role = "member"
	}
	tok := randomToken()
	var creator any
	if m.ID > 0 {
		creator = m.ID
	}
	res, err := s.db.Exec(`INSERT INTO invites(token_hash,email,role,created_by,created_at) VALUES(?,?,?,?,?)`,
		hashToken(tok), strings.TrimSpace(req.Email), req.Role, creator, now())
	if err != nil {
		http.Error(w, "create failed", http.StatusInternalServerError)
		return
	}
	id, _ := res.LastInsertId()
	s.bump()
	// The token appears only in this response; the inviting browser appends
	// the team private key as the link #fragment — the server never sees it.
	writeJSON(w, map[string]any{"id": id, "token": tok, "path": "/join/" + tok})
}

func (s *Server) handleInvitesList(w http.ResponseWriter, r *http.Request, m *Member) {
	type inviteRow struct {
		ID        int64  `json:"id"`
		Email     string `json:"email"`
		Role      string `json:"role"`
		CreatedAt int64  `json:"created_at"`
		Claimed   bool   `json:"claimed"`
	}
	var out []inviteRow
	rows, _ := s.db.Query(`SELECT id,email,role,created_at,claimed_at IS NOT NULL FROM invites ORDER BY id DESC`)
	if rows != nil {
		for rows.Next() {
			var iv inviteRow
			var claimed int
			rows.Scan(&iv.ID, &iv.Email, &iv.Role, &iv.CreatedAt, &claimed)
			iv.Claimed = claimed == 1
			out = append(out, iv)
		}
		rows.Close()
	}
	if out == nil {
		out = []inviteRow{}
	}
	writeJSON(w, map[string]any{"invites": out})
}

func (s *Server) handleInviteDelete(w http.ResponseWriter, r *http.Request, m *Member) {
	s.db.Exec(`DELETE FROM invites WHERE id=? AND claimed_at IS NULL`, pathID(r))
	s.bump()
	writeJSON(w, map[string]bool{"ok": true})
}

// handleJoinInfo lets the join page show the team name and any pre-filled
// email for a live invite — never key material.
func (s *Server) handleJoinInfo(w http.ResponseWriter, r *http.Request) {
	var email string
	err := s.db.QueryRow(`SELECT email FROM invites WHERE token_hash=? AND claimed_at IS NULL`,
		hashToken(r.PathValue("token"))).Scan(&email)
	if err != nil {
		http.Error(w, "invite not found", http.StatusNotFound)
		return
	}
	writeJSON(w, map[string]string{"team": s.teamName(), "email": email})
}

func (s *Server) handleJoin(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token string `json:"token"`
		Name  string `json:"name"`
		Email string `json:"email"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	var inviteID int64
	var role string
	err := s.db.QueryRow(`SELECT id,role FROM invites WHERE token_hash=? AND claimed_at IS NULL`,
		hashToken(req.Token)).Scan(&inviteID, &role)
	if err != nil {
		http.Error(w, "invite not found or already used", http.StatusNotFound)
		return
	}
	req.Name, req.Email = strings.TrimSpace(req.Name), strings.TrimSpace(strings.ToLower(req.Email))
	if req.Name == "" || !strings.Contains(req.Email, "@") {
		http.Error(w, "name and email required", http.StatusBadRequest)
		return
	}
	memberTok := randomToken()
	memberID, err := s.createMember(req.Name, req.Email, role, memberTok, now())
	if err != nil {
		http.Error(w, "member exists?", http.StatusBadRequest)
		return
	}
	s.addMemberToDefaultMailbox(memberID)
	s.db.Exec(`UPDATE invites SET claimed_at=? WHERE id=?`, now(), inviteID)
	s.bump()
	writeJSON(w, map[string]string{"member_token": memberTok})
}

// handleSetup is the first-owner bootstrap: the browser generates the team
// keypair, keeps the private half in the link fragment / localStorage, and
// posts only the public half here. The one-time setup token comes from
// `jelly add-team`.
func (s *Server) handleSetup(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token   string `json:"token"`
		TeamPub string `json:"team_pub"`
		Name    string `json:"name"`
		Email   string `json:"email"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	stored := s.getConfig("setup_token_hash")
	if stored == "" || s.getConfig("setup_complete") == "1" ||
		subtle.ConstantTimeCompare([]byte(hashToken(req.Token)), []byte(stored)) != 1 {
		http.Error(w, "setup unavailable", http.StatusForbidden)
		return
	}
	if _, err := b64urlDecode(req.TeamPub); err != nil || req.TeamPub == "" {
		http.Error(w, "bad team public key", http.StatusBadRequest)
		return
	}
	req.Name, req.Email = strings.TrimSpace(req.Name), strings.TrimSpace(strings.ToLower(req.Email))
	if req.Name == "" || !strings.Contains(req.Email, "@") {
		http.Error(w, "name and email required", http.StatusBadRequest)
		return
	}
	memberTok := randomToken()
	ownerID, err := s.createMember(req.Name, req.Email, "owner", memberTok, now())
	if err != nil {
		http.Error(w, "owner exists?", http.StatusBadRequest)
		return
	}
	s.addMemberToDefaultMailbox(ownerID)
	s.setConfig("team_pub", req.TeamPub)
	s.setConfig("setup_complete", "1")
	// The earliest sealable moment: greet the team through the real pipeline.
	s.ingestWelcome()
	s.bump()
	writeJSON(w, map[string]string{"member_token": memberTok})
}

func (s *Server) handleMemberUpdate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Role   *string `json:"role"`
		Active *bool   `json:"active"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	if req.Role != nil {
		switch *req.Role {
		case "member", "admin", "owner":
			s.db.Exec(`UPDATE members SET role=? WHERE id=?`, *req.Role, id)
		default:
			http.Error(w, "bad role", http.StatusBadRequest)
			return
		}
	}
	if req.Active != nil {
		s.db.Exec(`UPDATE members SET active=? WHERE id=?`, b2i(*req.Active), id)
	}
	s.bump()
	writeJSON(w, map[string]bool{"ok": true})
}
