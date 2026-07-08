// The Eleven connect broker: the one place the shared DNSimple OAuth client_id +
// client_secret live, so instances (and their bot sidecars) never hold the secret
// — the same move as the push relay for the APNs .p8. See docs/connected-services.md.
//
// It does two jobs, both for a CONFIDENTIAL OAuth client (DNSimple offers no
// public/PKCE client):
//
//  1. Redirect relay (GET /oauth/dnsimple/callback) — the single registered
//     redirect_uri for the whole fleet. DNSimple redirects here with a one-time
//     ?code; the broker bounces it back to the originating instance (read from an
//     allowlisted `state`). It sees only a single-use code — no secret, no token —
//     so a relay compromise leaks nothing usable.
//
//  2. Token exchange (POST /api/exchange) — a bot sidecar authenticates with a
//     per-instance bearer token and sends {code, state}; the broker swaps it for
//     an access token using the client_secret it holds, and returns the token.
//     It stores nothing; the sidecar seals the token to the member. This is the
//     one place that holds the secret and transiently sees a user token.
package main

import (
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"lchat/integrations"
)

const maxBodyBytes = 8 << 10

type Server struct {
	db        *DB
	adminHash string // sha256 of LCHAT_ADMIN_TOKEN; constant-time compared

	clientID     string
	clientSecret string
	redirectURI  string // the broker's own registered callback; sent verbatim at exchange
	authorizeURL string // where the browser sends the user to consent (public)
	tokenURL     string // DNSimple token endpoint (overridable for tests)
	http         *http.Client

	perInstance *rateLimiter
	global      *rateLimiter
}

func main() {
	addr := flag.String("addr", envOr("ADDR", ":1750"), "listen address (env: ADDR)")
	dbPath := flag.String("db", envOr("LCHAT_BROKER_DB", "broker.db"), "SQLite path (env: LCHAT_BROKER_DB)")
	flag.Parse()

	// Fail loud: a misconfigured broker breaks connecting services fleet-wide.
	admin := os.Getenv("LCHAT_ADMIN_TOKEN")
	clientID := os.Getenv("LCHAT_DNSIMPLE_CLIENT_ID")
	clientSecret := os.Getenv("LCHAT_DNSIMPLE_CLIENT_SECRET")
	redirectURI := os.Getenv("LCHAT_DNSIMPLE_REDIRECT_URI") // e.g. https://connect.elevenmessenger.com/oauth/dnsimple/callback
	if admin == "" || clientID == "" || clientSecret == "" || redirectURI == "" {
		log.Fatal("broker: LCHAT_ADMIN_TOKEN, LCHAT_DNSIMPLE_CLIENT_ID, LCHAT_DNSIMPLE_CLIENT_SECRET, LCHAT_DNSIMPLE_REDIRECT_URI are required")
	}

	db, err := openDB(*dbPath)
	if err != nil {
		log.Fatalf("open db: %v", err)
	}
	s := &Server{
		db:           db,
		adminHash:    hashToken(admin),
		clientID:     clientID,
		clientSecret: clientSecret,
		redirectURI:  redirectURI,
		authorizeURL: envOr("LCHAT_DNSIMPLE_AUTHORIZE_URL", "https://dnsimple.com/oauth/authorize"),
		tokenURL:     envOr("LCHAT_DNSIMPLE_TOKEN_URL", "https://api.dnsimple.com/v2/oauth/access_token"),
		http:         &http.Client{Timeout: 15 * time.Second},
		perInstance:  newRateLimiter(60, 10),
		global:       newRateLimiter(600, 100),
	}
	log.Printf("connect broker listening on %s (db: %s, redirect: %s)", *addr, *dbPath, redirectURI)
	if err := serve(*addr, s.handler()); err != nil {
		log.Fatal(err)
	}
}

// serve listens on addr: a "/"-prefixed addr is a unix socket (how the router
// fronts this service); otherwise a TCP address. Mirrors the push relay.
func serve(addr string, h http.Handler) error {
	if !strings.HasPrefix(addr, "/") {
		return http.ListenAndServe(addr, h)
	}
	if c, err := net.DialTimeout("unix", addr, 200*time.Millisecond); err == nil {
		c.Close()
		return fmt.Errorf("socket %s is already in use by another process", addr)
	}
	if err := os.Remove(addr); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove stale socket %s: %w", addr, err)
	}
	ln, err := net.Listen("unix", addr)
	if err != nil {
		return err
	}
	defer ln.Close()
	if err := os.Chmod(addr, 0o600); err != nil {
		return fmt.Errorf("chmod socket %s: %w", addr, err)
	}
	return http.Serve(ln, h)
}

func (s *Server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("GET /", s.root)

	// Public config: the non-secret OAuth params an instance needs to start a flow
	// (client_id, authorize URL, the broker's redirect_uri). No secret here — so
	// instances need NO DNSimple config of their own; they just ask the broker.
	mux.HandleFunc("GET /config", s.configHandler)

	// The public integrations registry (docs/integrations.md): the reviewed
	// manifests, so every instance's web catalog can grow between deploys.
	mux.HandleFunc("GET /registry", s.registryHandler)

	// Redirect relay: DNSimple's single registered redirect target for the fleet.
	mux.HandleFunc("GET /oauth/dnsimple/callback", s.callback)
	// Token exchange: a sidecar swaps a code for a token. Bearer instance token.
	mux.HandleFunc("POST /api/exchange", s.exchange)

	// Admin: mint / list / revoke per-instance tokens (rotation needs no redeploy).
	mux.HandleFunc("POST /api/admin/tokens", s.admin(s.mintHandler))
	mux.HandleFunc("GET /api/admin/tokens", s.admin(s.listHandler))
	mux.HandleFunc("DELETE /api/admin/tokens/{id}", s.admin(s.revokeHandler))

	return securityHeaders(mux)
}

func (s *Server) root(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Write([]byte("Eleven connect broker. Holds the OAuth app secret; relays codes; exchanges tokens. See docs/connected-services.md.\n"))
}

// configHandler serves the public OAuth params (no secret) so an instance can
// start a flow without holding any DNSimple config of its own.
func (s *Server) configHandler(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"client_id":     s.clientID,
		"authorize_url": s.authorizeURL,
		"redirect_uri":  s.redirectURI,
	})
}

// registryHandler serves the embedded integrations registry. It is public,
// reviewed data (no secrets live in a manifest) and deliberately CORS-open —
// instances' web clients may fetch the catalog cross-origin.
func (s *Server) registryHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	writeJSON(w, http.StatusOK, map[string]any{"schema": 1, "services": integrations.MustRegistry().List()})
}

// ---- redirect relay --------------------------------------------------------

// callback is the fleet's single registered redirect_uri. DNSimple sends a
// one-time ?code (or ?error) + the ?state we minted. `state` is
// base64url(origin) + "." + nonce; we decode the origin, refuse it unless an
// admin has registered it (originAllowed — so this can never be an open
// redirector), and 302 the code+state on to that instance's own callback page,
// which hands it to the app. We hold nothing and see only a single-use code.
func (s *Server) callback(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	state := q.Get("state")
	dot := strings.IndexByte(state, '.')
	if dot <= 0 {
		http.Error(w, "bad state", http.StatusBadRequest)
		return
	}
	originBytes, err := base64.RawURLEncoding.DecodeString(state[:dot])
	if err != nil {
		http.Error(w, "bad state", http.StatusBadRequest)
		return
	}
	origin := string(originBytes)
	if !s.db.originAllowed(origin) {
		// Never redirect to an unregistered origin.
		http.Error(w, "unknown instance", http.StatusBadRequest)
		return
	}
	dest, err := url.Parse(origin + "/oauth/dnsimple/callback")
	if err != nil {
		http.Error(w, "bad origin", http.StatusBadRequest)
		return
	}
	fwd := url.Values{}
	fwd.Set("state", state)
	if code := q.Get("code"); code != "" {
		fwd.Set("code", code)
	}
	if e := q.Get("error"); e != "" { // relay a user cancellation/denial too
		fwd.Set("error", e)
	}
	dest.RawQuery = fwd.Encode()
	http.Redirect(w, r, dest.String(), http.StatusFound)
}

// ---- token exchange --------------------------------------------------------

func (s *Server) exchange(w http.ResponseWriter, r *http.Request) {
	origin, ok := s.db.authInstance(bearerToken(r))
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if !s.perInstance.allow(origin) || !s.global.allow("*") {
		http.Error(w, "rate limited", http.StatusTooManyRequests)
		return
	}
	var body struct {
		Code  string `json:"code"`
		State string `json:"state"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxBodyBytes)).Decode(&body); err != nil || body.Code == "" {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}

	token, err := s.exchangeCode(body.Code, body.State)
	if err != nil {
		// Log the failure for us (never the code or token), return a generic error.
		log.Printf("exchange[%s]: %v", origin, err)
		http.Error(w, "exchange failed", http.StatusBadGateway)
		return
	}
	// The access token is returned to the caller and never persisted or logged.
	writeJSON(w, http.StatusOK, map[string]any{"access_token": token})
}

// exchangeCode swaps an authorization code for an access token as a confidential
// client (client_secret held here). Standard OAuth token request, form-encoded.
func (s *Server) exchangeCode(code, state string) (string, error) {
	form := url.Values{}
	form.Set("grant_type", "authorization_code")
	form.Set("client_id", s.clientID)
	form.Set("client_secret", s.clientSecret)
	form.Set("code", code)
	form.Set("redirect_uri", s.redirectURI)
	if state != "" {
		form.Set("state", state)
	}
	resp, err := s.http.Post(s.tokenURL, "application/x-www-form-urlencoded", strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, maxBodyBytes))
	var out struct {
		AccessToken string `json:"access_token"`
		Message     string `json:"message"`
	}
	_ = json.Unmarshal(raw, &out)
	if resp.StatusCode != http.StatusOK || out.AccessToken == "" {
		if out.Message != "" {
			return "", fmt.Errorf("provider %d: %s", resp.StatusCode, out.Message)
		}
		return "", fmt.Errorf("provider %d", resp.StatusCode)
	}
	return out.AccessToken, nil
}

// ---- admin -----------------------------------------------------------------

func (s *Server) admin(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(hashToken(bearerToken(r))), []byte(s.adminHash)) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		next(w, r)
	}
}

func (s *Server) mintHandler(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Label string `json:"label"` // the instance ORIGIN, e.g. https://test.example.com
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<10)).Decode(&body) != nil || body.Label == "" {
		http.Error(w, "label (instance origin) required", http.StatusBadRequest)
		return
	}
	id, token, err := s.db.mintToken(body.Label)
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"id": id, "label": body.Label, "token": token})
}

func (s *Server) listHandler(w http.ResponseWriter, r *http.Request) {
	tokens, err := s.db.listTokens()
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"tokens": tokens})
}

func (s *Server) revokeHandler(w http.ResponseWriter, r *http.Request) {
	deleted, err := s.db.revokeToken(r.PathValue("id"))
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	if !deleted {
		http.Error(w, "no such token", http.StatusNotFound)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// ---- middleware & helpers --------------------------------------------------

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

func bearerToken(r *http.Request) string {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if len(h) > len(p) && h[:len(p)] == p {
		return h[len(p):]
	}
	return ""
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(v); err != nil {
		log.Printf("write json: %v", err)
	}
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// ---- rate limiting (per-key token bucket, copied from push/main.go) --------

type rateLimiter struct {
	mu      sync.Mutex
	buckets map[string]*bucket
	burst   float64
	perSec  float64
}

type bucket struct {
	tokens float64
	last   time.Time
}

func newRateLimiter(burst, perSec float64) *rateLimiter {
	return &rateLimiter{buckets: map[string]*bucket{}, burst: burst, perSec: perSec}
}

func (rl *rateLimiter) allow(key string) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	now := time.Now()
	if len(rl.buckets) > 10000 {
		for k, b := range rl.buckets {
			if b.tokens >= rl.burst || now.Sub(b.last) > time.Hour {
				delete(rl.buckets, k)
			}
		}
	}
	b, ok := rl.buckets[key]
	if !ok {
		b = &bucket{tokens: rl.burst, last: now}
		rl.buckets[key] = b
	}
	b.tokens += now.Sub(b.last).Seconds() * rl.perSec
	if b.tokens > rl.burst {
		b.tokens = rl.burst
	}
	b.last = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}
