package main

// The cloud provisioner: the public, policy-enforcing face of instance creation
// (→ cloud.elevenmessenger.com). Callers are home servers holding a minted
// bearer token; each request names an opaque requester (the home server's
// random user id) so a per-user quota can hold. The actual creation happens in
// the control daemon (controld.go) over its local socket — this service is
// deliberately unprivileged and sandboxed, holding policy (tokens, quotas, slug
// generation) and no root powers. Any box running the lchat router can enable
// it. See docs/cloud-provisioner.md.

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// spaceUnavailableMsg is the member-facing "we're full" message, relayed
// verbatim by home servers and shown by clients.
const spaceUnavailableMsg = "We can't create a new Eleven space right now — please try again later."

// Slug wordlists: friendly, short, unambiguous (no near-homophones, nothing a
// space owner would mind in their address). ~40×48×90 ≈ 170k combinations;
// collisions just re-roll.
var slugAdjectives = []string{
	"amber", "aqua", "azure", "bold", "brave", "bright", "calm", "cedar",
	"clear", "coral", "cosy", "crisp", "eager", "early", "fair", "fern",
	"fleet", "fresh", "gentle", "gold", "green", "happy", "hazel", "indigo",
	"ivory", "jade", "keen", "kind", "lively", "lucky", "lunar", "maple",
	"merry", "noble", "olive", "pearl", "plum", "quiet", "rosy", "royal",
	"sage", "scarlet", "silver", "sunny", "swift", "teal", "violet", "warm",
}

var slugNouns = []string{
	"badger", "bay", "beacon", "birch", "bloom", "brook", "cabin", "canyon",
	"cave", "cliff", "cove", "crane", "creek", "dawn", "deer",
	"delta", "dune", "falcon", "fig", "finch", "fjord", "fox", "garden",
	"glen", "grove", "harbor", "heron", "hill", "lake", "lark", "leaf",
	"lynx", "meadow", "moss", "oak", "orchard", "otter", "owl", "pine",
	"pond", "rain", "reef", "river", "robin", "sparrow", "spring", "stone",
	"summit", "swan", "tide", "trail", "valley", "willow", "wolf", "wren",
}

// reservedSlugs are labels that must never become a space, even if a wordlist
// edit accidentally introduces one — existing or plausible sibling hostnames
// and generic infrastructure names.
var reservedSlugs = map[string]bool{
	"www": true, "mail": true, "api": true, "app": true, "admin": true,
	"home": true, "push": true, "cloud": true, "team": true, "spaces": true,
	"chat": true, "test": true, "staging": true, "status": true, "docs": true,
	"blog": true, "help": true, "support": true, "store": true, "shop": true,
}

// generateSlug rolls a friendly space address label: adjective-noun-NN.
func generateSlug() (string, error) {
	pick := func(n int) (int, error) {
		v, err := rand.Int(rand.Reader, big.NewInt(int64(n)))
		if err != nil {
			return 0, err
		}
		return int(v.Int64()), nil
	}
	a, err := pick(len(slugAdjectives))
	if err != nil {
		return "", err
	}
	n, err := pick(len(slugNouns))
	if err != nil {
		return "", err
	}
	num, err := pick(90)
	if err != nil {
		return "", err
	}
	slug := fmt.Sprintf("%s-%s-%d", slugAdjectives[a], slugNouns[n], num+10)
	if reservedSlugs[slug] {
		return generateSlug()
	}
	return slug, nil
}

// cloudServer is the provisioner's HTTP surface.
type cloudServer struct {
	db           *cloudDB
	adminHash    string // sha256 of LCHAT_ADMIN_TOKEN; gates token mint/list/revoke
	controlToken string
	control      *http.Client // dials the control daemon's unix socket
	baseDomain   string       // spaces land at <slug>.<baseDomain>
	quota        int          // max spaces per (caller, requester)
}

func (s *cloudServer) handler() http.Handler {
	mux := http.NewServeMux()
	// The provisioning surface: bearer caller token (a home server).
	mux.HandleFunc("POST /api/instances", s.callerAuth(s.createSpaceHandler))
	mux.HandleFunc("GET /api/instances", s.callerAuth(s.listSpacesHandler))
	// Admin surface: mint / list / revoke caller tokens at runtime (mirrors the
	// push relay's admin API).
	mux.HandleFunc("POST /api/admin/tokens", s.admin(s.mintTokenHandler))
	mux.HandleFunc("GET /api/admin/tokens", s.admin(s.listTokensHandler))
	mux.HandleFunc("DELETE /api/admin/tokens/{id}", s.admin(s.revokeTokenHandler))
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { fmt.Fprintln(w, "ok") })
	return mux
}

// callerAuth resolves the bearer token to a caller id and passes it via the
// request context.
type callerKey struct{}

func (s *cloudServer) callerAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id, ok := s.db.authCaller(bearerTokenHeader(r))
		if !ok {
			writeControlErr(w, http.StatusUnauthorized, "unauthorized", "bad or missing caller token")
			return
		}
		next(w, r.WithContext(context.WithValue(r.Context(), callerKey{}, id)))
	}
}

func (s *cloudServer) admin(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !tokenHashEqual(bearerTokenHeader(r), s.adminHash) {
			writeControlErr(w, http.StatusUnauthorized, "unauthorized", "bad or missing admin token")
			return
		}
		next(w, r)
	}
}

// createSpaceHandler provisions one instance for a requester: quota check, roll
// a slug, ask the control daemon to create it, record it in the ledger.
func (s *cloudServer) createSpaceHandler(w http.ResponseWriter, r *http.Request) {
	callerID := r.Context().Value(callerKey{}).(string)
	var req struct {
		Requester string `json:"requester"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}
	req.Requester = strings.TrimSpace(req.Requester)
	if req.Requester == "" || len(req.Requester) > 128 {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "requester required (opaque id, ≤128 chars)")
		return
	}

	n, err := s.db.spaceCount(callerID, req.Requester)
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "create_failed", "db error")
		return
	}
	if n >= s.quota {
		writeControlErr(w, http.StatusConflict, "quota_exceeded",
			fmt.Sprintf("this account already has %d spaces (the limit)", n))
		return
	}

	// Roll slugs until one is free; host_exists means an unlucky collision with
	// an existing route, so just re-roll. Anything else is final.
	for attempt := 0; attempt < 3; attempt++ {
		slug, err := generateSlug()
		if err != nil {
			writeControlErr(w, http.StatusInternalServerError, "create_failed", "slug generation failed")
			return
		}
		host := slug + "." + s.baseDomain
		status, body, err := s.controlCreate(host)
		if err != nil {
			log.Printf("cloud: control call for %s: %v", host, err)
			writeControlErr(w, http.StatusBadGateway, "create_failed", "the box's control daemon is unreachable")
			return
		}
		switch {
		case status == http.StatusCreated:
			if err := s.db.insertSpace(host, callerID, req.Requester); err != nil {
				// The instance exists but the ledger write failed — log loudly; the
				// requester keeps the space, quota under-counts by one.
				log.Printf("cloud: ledger insert for %s failed: %v", host, err)
			}
			log.Printf("cloud: created %s (caller %.8s…)", host, callerID)
			writeJSON(w, http.StatusCreated, map[string]any{
				"host":       host,
				"url":        body["url"],
				"setup_link": body["setup_link"],
			})
			return
		case status == http.StatusConflict && body["error"] == "host_exists":
			continue // collision — re-roll
		case status == http.StatusServiceUnavailable:
			// The box is full: relay the stable code with the member-facing message.
			writeControlErr(w, http.StatusServiceUnavailable, "at_capacity", spaceUnavailableMsg)
			return
		default:
			msg, _ := body["message"].(string)
			log.Printf("cloud: control create %s: HTTP %d %s", host, status, msg)
			writeControlErr(w, http.StatusBadGateway, "create_failed", "space creation failed")
			return
		}
	}
	writeControlErr(w, http.StatusInternalServerError, "create_failed", "could not find a free address")
}

// controlCreate posts one creation request to the control daemon.
func (s *cloudServer) controlCreate(host string) (int, map[string]any, error) {
	payload, _ := json.Marshal(controlCreateReq{Host: host})
	req, err := http.NewRequest("POST", "http://control/instances", bytes.NewReader(payload))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+s.controlToken)
	req.Header.Set("Content-Type", "application/json")
	resp, err := s.control.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	var body map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return resp.StatusCode, map[string]any{}, nil
	}
	return resp.StatusCode, body, nil
}

func (s *cloudServer) listSpacesHandler(w http.ResponseWriter, r *http.Request) {
	callerID := r.Context().Value(callerKey{}).(string)
	requester := strings.TrimSpace(r.URL.Query().Get("requester"))
	if requester == "" {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "requester query param required")
		return
	}
	spaces, err := s.db.listSpaces(callerID, requester)
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "list_failed", "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"spaces": spaces})
}

// ---- admin: caller tokens ---------------------------------------------------

func (s *cloudServer) mintTokenHandler(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Label string `json:"label"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil || strings.TrimSpace(req.Label) == "" {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "label required")
		return
	}
	id, token, err := s.db.mintCallerToken(strings.TrimSpace(req.Label))
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "mint_failed", "db error")
		return
	}
	// The one time the plaintext token is ever visible.
	writeJSON(w, http.StatusOK, map[string]any{"id": id, "label": req.Label, "token": token})
}

func (s *cloudServer) listTokensHandler(w http.ResponseWriter, r *http.Request) {
	tokens, err := s.db.listCallerTokens()
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "list_failed", "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"tokens": tokens})
}

func (s *cloudServer) revokeTokenHandler(w http.ResponseWriter, r *http.Request) {
	ok, err := s.db.revokeCallerToken(r.PathValue("id"))
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "revoke_failed", "db error")
		return
	}
	if !ok {
		writeControlErr(w, http.StatusNotFound, "not_found", "no such token")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// readControlToken finds the control bearer token: systemd LoadCredential first
// (how the lchat-cloud unit receives it without the file being readable by the
// lchat user), then an explicit file path (dev).
func readControlToken() (string, error) {
	if dir := os.Getenv("CREDENTIALS_DIRECTORY"); dir != "" {
		if b, err := os.ReadFile(filepath.Join(dir, "control-token")); err == nil {
			return string(trimNL(b)), nil
		}
	}
	if p := os.Getenv("LCHAT_CONTROL_TOKEN_FILE"); p != "" {
		b, err := os.ReadFile(p)
		if err != nil {
			return "", err
		}
		return string(trimNL(b)), nil
	}
	return "", fmt.Errorf("no control token: need systemd LoadCredential=control-token:… or LCHAT_CONTROL_TOKEN_FILE")
}

// runCloud: `lchat cloud` — serve the public provisioning API (fronted by the
// router as a 'service' route, e.g. at cloud.elevenmessenger.com).
func runCloud(args []string) {
	fs := flag.NewFlagSet("cloud", flag.ExitOnError)
	addr := fs.String("addr", envOr("ADDR", ":1749"), "TCP listen address (dev; production uses --socket)")
	socketPath := fs.String("socket", envOr("LCHAT_SOCKET", ""), "unix socket to serve on instead of -addr")
	dbPath := fs.String("db", envOr("LCHAT_CLOUD_DB", "cloud.db"), "provisioner SQLite path")
	baseDomain := fs.String("base-domain", os.Getenv("LCHAT_CLOUD_BASE_DOMAIN"), "domain spaces are created under (required; needs wildcard DNS at this box)")
	quota := fs.Int("quota", envInt("LCHAT_CLOUD_QUOTA", 3), "max spaces per caller+requester")
	controlSocket := fs.String("control-socket", envOr("LCHAT_CONTROL_SOCKET", "/run/lchat/control.sock"), "the control daemon's unix socket")
	_ = fs.Parse(args)

	if *baseDomain == "" || !validHost("x."+*baseDomain) {
		die("cloud: --base-domain (env LCHAT_CLOUD_BASE_DOMAIN) is required, e.g. elevenmessenger.com")
	}
	admin := os.Getenv("LCHAT_ADMIN_TOKEN")
	if admin == "" {
		die("cloud: LCHAT_ADMIN_TOKEN is required (gates caller-token minting)")
	}
	controlToken, err := readControlToken()
	if err != nil {
		die("cloud: %v", err)
	}
	db, err := openCloudDB(*dbPath)
	if err != nil {
		die("cloud: open db: %v", err)
	}

	s := &cloudServer{
		db:           db,
		adminHash:    hashToken(admin),
		controlToken: controlToken,
		control:      controlClient(*controlSocket),
		baseDomain:   *baseDomain,
		quota:        *quota,
	}
	ln, where, err := listen(*addr, *socketPath)
	if err != nil {
		die("cloud: listen: %v", err)
	}
	log.Printf("cloud: provisioning %s spaces on %s (db %s, quota %d)", *baseDomain, where, *dbPath, *quota)
	srv := &http.Server{Handler: s.handler(), ReadHeaderTimeout: 10 * time.Second}
	if err := srv.Serve(ln); err != nil {
		log.Fatal(err)
	}
}

// controlClient dials the control daemon's unix socket. Creation waits on a
// real instance start + health check, so the timeout is generous.
func controlClient(socket string) *http.Client {
	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			},
		},
	}
}
