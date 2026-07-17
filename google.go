package main

// 🤖 The Google/Gmail email-setup integration — Rails Jelly's GoogleAuth model
// (app/models/google_auth.rb), its watch lifecycle, and its Gmail sync jobs,
// folded into one file: MX-based provider detection, the OAuth connect flow,
// Gmail push-notification inbound (users.watch → Pub/Sub → history.list →
// messages.get), Gmail API outbound (users.messages.send), and the error
// taxonomy that keeps status honest (needs_reauth / retry-with-backoff /
// permanent, mirroring with_authorized_client + needs_reauthorization?).
//
// HONEST LIMITS: this code has never talked to real Google — every request it
// has ever made went to a test double. A real deployment additionally needs:
//   - an OAuth client in Google Cloud Console (web application type) with
//     https://<team-host>/api/google/callback as an authorized redirect URI,
//     exported as GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET;
//   - the Gmail API enabled on that project, and Google's OAuth verification
//     for the restricted gmail.modify scope before non-test users can consent;
//   - a Pub/Sub topic (GOOGLE_PUBSUB_TOPIC, "projects/<p>/topics/<t>") with
//     gmail-api-push@system.gserviceaccount.com granted Publisher, plus a push
//     subscription pointing at https://<team-host>/api/inbound/gmail?token=…;
//   - domain verification for the push endpoint host.
// Known simplifications, called out inline: only INBOX is watched (outbound is
// stored at send time, so mail sent from Gmail's own UI won't appear here);
// non-UTF-8 part charsets are passed through undecoded; outbound headers are
// UTF-8-as-is rather than per-word RFC 2047 encoded (SMTPUTF8 territory).
//
// The deliberate storage exception, stated plainly: google_refresh_token and
// google_access_token live READABLE in config — not hash-only like every other
// credential here. A hash can only verify a presented secret; the server must
// PRESENT this one to Google unattended (push-triggered syncs, watch renewal,
// relay), so hashing it would be theatre — the same reasoning as the
// autoresponder template. The plaintext-at-rest table in
// docs/jelly-on-eleven.md needs a row for the google_* keys when this lands.

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net"
	"net/http"
	"net/mail"
	"net/textproto"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Swappable endpoints and knobs, the postmarkAPI pattern: tests point these at
// an httptest server and shrink the backoff to milliseconds.
var (
	googleAuthURL     = "https://accounts.google.com/o/oauth2/v2/auth"
	googleTokenURL    = "https://oauth2.googleapis.com/token"
	googleAPIBase     = "https://gmail.googleapis.com/gmail/v1"
	googleRetryDelays = []time.Duration{1 * time.Second, 4 * time.Second} // 3 attempts total
	googleSleep       = time.Sleep
	lookupMX          = net.LookupMX
	googleHTTPClient  = &http.Client{Timeout: 15 * time.Second}
)

const googleScopes = "https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/gmail.send"

// Watch lifecycle: Gmail watches live ~7 days; renew inside the last 48h
// (Rails' with_expiring_watch window), checked hourly.
const googleWatchRenewAhead = int64(48 * 60 * 60 * 1000)

var googleRenewInterval = time.Hour

// Read lazily so serve()/newServer() stay untouched — unset env just means the
// connect flow reports itself unconfigured.
func googleClientID() string     { return strings.TrimSpace(os.Getenv("GOOGLE_CLIENT_ID")) }
func googleClientSecret() string { return strings.TrimSpace(os.Getenv("GOOGLE_CLIENT_SECRET")) }

// gmailPushPlain keeps the freshly minted push token in memory so status can
// show the full push URL while this process lives. Only its HASH is stored
// (gmail_push_token_hash) — same posture as the Postmark inbound token. After
// a restart the URL can't be reprinted; reconnecting mints a new one.
var (
	gmailPushMu    sync.Mutex
	gmailPushPlain string
)

func setGmailPushPlain(tok string) {
	gmailPushMu.Lock()
	gmailPushPlain = tok
	gmailPushMu.Unlock()
}

func getGmailPushPlain() string {
	gmailPushMu.Lock()
	defer gmailPushMu.Unlock()
	return gmailPushPlain
}

// ---- routes -------------------------------------------------------------------

// registerGoogleRoutes wires this file's endpoints; main.go's handler() calls
// it once (the single integration point, so this file stays additive).
func (s *Server) registerGoogleRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /api/email-setup/detect", s.auth(s.handleEmailSetupDetect))
	mux.HandleFunc("GET /api/google/connect-url", s.auth(s.handleGoogleConnectURL))
	mux.HandleFunc("GET /api/google/callback", s.handleGoogleCallback) // Google's browser redirect; state is the auth
	mux.HandleFunc("POST /api/google/disconnect", s.adminAuth(s.handleGoogleDisconnect))
	mux.HandleFunc("GET /api/google/status", s.auth(s.handleGoogleStatus))
	mux.HandleFunc("POST /api/inbound/gmail", s.handleGmailPush) // Pub/Sub push; its own token, like the Postmark webhook
}

// ---- MX detection ----------------------------------------------------------------

// detectEmailHost classifies a domain by its MX records: "google" when any MX
// host mentions google.com/googlemail.com, "other" for everything else
// (including lookup failure — a UI hint, never a security decision).
func detectEmailHost(domain string) (provider string) {
	mxs, err := lookupMX(domain)
	if err != nil {
		return "other"
	}
	for _, mx := range mxs {
		h := strings.ToLower(strings.TrimSuffix(mx.Host, "."))
		if strings.Contains(h, "google.com") || strings.Contains(h, "googlemail.com") {
			return "google"
		}
	}
	return "other"
}

func (s *Server) handleEmailSetupDetect(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Address string `json:"address"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	addr := strings.TrimSpace(req.Address)
	if a, err := mail.ParseAddress(addr); err == nil {
		addr = a.Address
	}
	at := strings.LastIndex(addr, "@")
	if at < 0 || at == len(addr)-1 {
		http.Error(w, "a valid address is required", http.StatusBadRequest)
		return
	}
	domain := strings.ToLower(addr[at+1:])
	// The Postmark webhook URL pattern for this team. The token itself is
	// hash-stored, so only the placeholder form can be shown here.
	webhook := "https://" + firstNonEmpty(s.baseHost, "your-team.example") +
		"/api/inbound/postmark?token=<your inbound token>"
	writeJSON(w, map[string]any{
		"provider":          detectEmailHost(domain),
		"domain":            domain,
		"webhook_url":       webhook,
		"google_configured": googleClientID() != "" && googleClientSecret() != "",
	})
}

// ---- OAuth connect flow --------------------------------------------------------------

// googleRedirectBase is where Google sends the browser back: overridable via
// config for localhost-style development, else this team's host.
func (s *Server) googleRedirectBase() string {
	if b := s.getConfig("google_redirect_base"); b != "" {
		return strings.TrimSuffix(b, "/")
	}
	return "https://" + firstNonEmpty(s.baseHost, "localhost:2318")
}

func (s *Server) handleGoogleConnectURL(w http.ResponseWriter, r *http.Request, m *Member) {
	if googleClientID() == "" || googleClientSecret() == "" {
		http.Error(w, "Google integration is not configured on this server (set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET)", http.StatusBadRequest)
		return
	}
	// Single-use CSRF state, hash-stored like every other secret.
	state := randomToken()
	s.setConfig("google_oauth_state_hash", hashToken(state))
	q := url.Values{
		"client_id":     {googleClientID()},
		"redirect_uri":  {s.googleRedirectBase() + "/api/google/callback"},
		"response_type": {"code"},
		"scope":         {googleScopes},
		"access_type":   {"offline"}, // we need a refresh token to act unattended
		"prompt":        {"consent"}, // re-consent guarantees a refresh token on reconnect
		"state":         {state},
	}
	writeJSON(w, map[string]string{"url": googleAuthURL + "?" + q.Encode()})
}

func (s *Server) handleGoogleCallback(w http.ResponseWriter, r *http.Request) {
	state := r.URL.Query().Get("state")
	stored := s.getConfig("google_oauth_state_hash")
	if state == "" || stored == "" || hashToken(state) != stored {
		http.Error(w, "bad state", http.StatusForbidden)
		return
	}
	s.setConfig("google_oauth_state_hash", "") // single-use

	if errParam := r.URL.Query().Get("error"); errParam != "" {
		serveGoogleResultPage(w, http.StatusBadRequest, "Connection failed",
			"Google reported: "+errParam+". You can close this tab and try again.", "")
		return
	}
	code := r.URL.Query().Get("code")
	if code == "" {
		http.Error(w, "missing code", http.StatusBadRequest)
		return
	}

	tok, err := s.googleExchangeCode(code)
	if err != nil {
		serveGoogleResultPage(w, http.StatusBadGateway, "Connection failed",
			"The authorization code could not be exchanged: "+err.Error(), "")
		return
	}
	s.setConfig("google_refresh_token", tok.RefreshToken)
	s.setConfig("google_access_token", tok.AccessToken)
	s.setConfig("google_token_expiry", strconv.FormatInt(now()+tok.ExpiresIn*1000, 10))
	s.setConfig("google_connected_at", strconv.FormatInt(now(), 10))
	s.setConfig("google_error", "")
	s.setConfig("google_last_error", "")
	// A fresh connection restarts history from the new watch's baseline —
	// whatever cursor a previous connection left behind is meaningless now.
	s.setConfig("google_last_history_id", "")

	// Which mailbox did we just connect? (Rails reads it off the client too.)
	var prof struct {
		EmailAddress string `json:"emailAddress"`
	}
	if err := s.googleCall("GET", googleAPIBase+"/users/me/profile", nil, &prof); err == nil {
		s.setConfig("google_email", prof.EmailAddress)
	}

	// Mint the Pub/Sub push token (hash-stored; the plaintext is shown once
	// below and via status while this process lives).
	pushTok := randomToken()
	s.setConfig("gmail_push_token_hash", hashToken(pushTok))
	setGmailPushPlain(pushTok)
	pushURL := s.googleRedirectBase() + "/api/inbound/gmail?token=" + pushTok

	watchNote := ""
	if err := s.setupGmailWatch(); err != nil {
		watchNote = "Inbound push could not be configured yet: " + err.Error() +
			". The status panel in the app shows the details."
	}
	s.startGmailWatchRenewer()
	s.bumpBoot()

	body := "Connected as " + firstNonEmpty(s.getConfig("google_email"), "your Google account") +
		" — you can close this tab."
	if watchNote != "" {
		body += " " + watchNote
	}
	serveGoogleResultPage(w, http.StatusOK, "Connected", body, pushURL)
}

// serveGoogleResultPage renders the tiny post-OAuth page inline — no template
// file for two sentences. All dynamic values are escaped.
func serveGoogleResultPage(w http.ResponseWriter, status int, title, body, pushURL string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	push := ""
	if pushURL != "" {
		push = "<p>Point your Google Cloud Pub/Sub push subscription at:<br><code>" +
			html.EscapeString(pushURL) + "</code><br><small>Shown once — the server keeps only a hash of this token.</small></p>"
	}
	fmt.Fprintf(w, `<!doctype html><meta charset="utf-8"><title>%s</title>
<body style="font-family:system-ui;max-width:38rem;margin:4rem auto;line-height:1.5">
<h1>%s</h1><p>%s</p>%s</body>`,
		html.EscapeString(title), html.EscapeString(title), html.EscapeString(body), push)
}

type googleToken struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"`
}

func (s *Server) googleExchangeCode(code string) (*googleToken, error) {
	form := url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {code},
		"client_id":     {googleClientID()},
		"client_secret": {googleClientSecret()},
		"redirect_uri":  {s.googleRedirectBase() + "/api/google/callback"},
	}
	resp, err := googleHTTPClient.PostForm(googleTokenURL, form)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("token endpoint: HTTP %d", resp.StatusCode)
	}
	var tok googleToken
	if err := json.Unmarshal(raw, &tok); err != nil {
		return nil, err
	}
	if tok.RefreshToken == "" {
		// Without offline access we can't act unattended — refuse half-connects.
		return nil, errors.New("no refresh token granted")
	}
	return &tok, nil
}

func (s *Server) handleGoogleDisconnect(w http.ResponseWriter, r *http.Request, m *Member) {
	s.stopGmailWatch() // best-effort: clearing local state matters more than the stop call
	for _, key := range []string{
		"google_refresh_token", "google_access_token", "google_token_expiry",
		"google_email", "google_connected_at", "google_error", "google_last_error",
		"google_watch_expiration", "google_last_history_id", "gmail_push_token_hash",
	} {
		s.setConfig(key, "")
	}
	setGmailPushPlain("")
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleGoogleStatus(w http.ResponseWriter, r *http.Request, m *Member) {
	connected := s.getConfig("google_refresh_token") != ""
	gerr := s.getConfig("google_error")
	watchExp, _ := strconv.ParseInt(s.getConfig("google_watch_expiration"), 10, 64)
	connectedAt, _ := strconv.ParseInt(s.getConfig("google_connected_at"), 10, 64)
	var lastErr any
	if raw := s.getConfig("google_last_error"); raw != "" {
		lastErr = json.RawMessage(raw)
	}
	out := map[string]any{
		"connected":         connected,
		"email":             s.getConfig("google_email"),
		"connected_at":      connectedAt,
		"watch_expiration":  watchExp,
		"last_history_id":   s.getConfig("google_last_history_id"),
		"error":             gerr,
		"last_error":        lastErr,
		"needs_reauth":      gerr == "needs_reauth",
		"google_configured": googleClientID() != "" && googleClientSecret() != "",
	}
	if p := getGmailPushPlain(); p != "" && connected {
		out["push_url"] = s.googleRedirectBase() + "/api/inbound/gmail?token=" + p
	}
	if connected {
		// A restart parks the renewer until Google activity resumes; the status
		// poll every open modal performs is that resume signal.
		s.startGmailWatchRenewer()
		go s.maybeRenewGmailWatch()
	}
	writeJSON(w, out)
}

// ---- token management -----------------------------------------------------------

// googleAccessToken returns a live access token, refreshing when within 60s of
// expiry — GoogleAuth#with_authorized_client's fetch_access_token! half. An
// invalid_grant answer marks the connection needs_reauth (the refresh token
// was revoked or expired), exactly like mark_as_needs_reauthorization!.
func (s *Server) googleAccessToken() (string, error) {
	refresh := s.getConfig("google_refresh_token")
	if refresh == "" {
		return "", errors.New("google not connected")
	}
	tok := s.getConfig("google_access_token")
	exp, _ := strconv.ParseInt(s.getConfig("google_token_expiry"), 10, 64)
	if tok != "" && exp-now() > 60_000 {
		return tok, nil
	}
	form := url.Values{
		"grant_type":    {"refresh_token"},
		"refresh_token": {refresh},
		"client_id":     {googleClientID()},
		"client_secret": {googleClientSecret()},
	}
	resp, err := googleHTTPClient.PostForm(googleTokenURL, form)
	if err != nil {
		s.recordGoogleError("token refresh unreachable: " + err.Error())
		return "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != 200 {
		if strings.Contains(string(raw), "invalid_grant") {
			s.setConfig("google_error", "needs_reauth")
			s.recordGoogleError("refresh token rejected (invalid_grant) — reconnect Google")
			return "", errors.New("google authorization revoked or expired (needs reauthorization)")
		}
		s.recordGoogleError(fmt.Sprintf("token refresh failed: HTTP %d", resp.StatusCode))
		return "", fmt.Errorf("token refresh: HTTP %d", resp.StatusCode)
	}
	var t googleToken
	if err := json.Unmarshal(raw, &t); err != nil {
		return "", err
	}
	s.setConfig("google_access_token", t.AccessToken)
	s.setConfig("google_token_expiry", strconv.FormatInt(now()+t.ExpiresIn*1000, 10))
	if t.RefreshToken != "" { // Google occasionally rotates it; keep the new one (Rails does)
		s.setConfig("google_refresh_token", t.RefreshToken)
	}
	// A successful refresh is recovery from any earlier auth trouble.
	if s.getConfig("google_error") == "needs_reauth" {
		s.setConfig("google_error", "")
	}
	return t.AccessToken, nil
}

// ---- API call plumbing: classify, retry, record -----------------------------------

// googleAPIError carries the status so callers can branch (the history 404).
type googleAPIError struct {
	Status int
	Body   string
}

func (e *googleAPIError) Error() string { return fmt.Sprintf("google api: HTTP %d", e.Status) }

// recordGoogleError keeps the newest failure in config for the status surface
// (GoogleAuth#record_error, minus the events table). Messages here are API
// metadata, never mail content.
func (s *Server) recordGoogleError(msg string) {
	meta, _ := json.Marshal(map[string]any{"error": msg, "at": now()})
	s.setConfig("google_last_error", string(meta))
}

// googleCall performs one authenticated Gmail API request with the Rails
// integration's error taxonomy: 401 → one forced token refresh then retry,
// still 401 → needs_reauth; 429/5xx/network → backoff retries (3 attempts);
// other 4xx → permanent, recorded. Success clears google_last_error.
func (s *Server) googleCall(method, callURL string, body, out any) error {
	var payload []byte
	if body != nil {
		var err error
		if payload, err = json.Marshal(body); err != nil {
			return err
		}
	}
	refreshed := false
	backoffs := 0
	for {
		tok, err := s.googleAccessToken()
		if err != nil {
			return err
		}
		var rd io.Reader
		if payload != nil {
			rd = bytes.NewReader(payload)
		}
		req, err := http.NewRequest(method, callURL, rd)
		if err != nil {
			return err
		}
		req.Header.Set("Authorization", "Bearer "+tok)
		if payload != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := googleHTTPClient.Do(req)
		if err != nil {
			if backoffs < len(googleRetryDelays) { // network trouble retries like a 5xx
				googleSleep(googleRetryDelays[backoffs])
				backoffs++
				continue
			}
			s.recordGoogleError("google api unreachable: " + err.Error())
			return err
		}
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
		resp.Body.Close()
		switch {
		case resp.StatusCode == 401:
			if !refreshed {
				refreshed = true
				s.setConfig("google_token_expiry", "0") // force a refresh on the next loop
				continue
			}
			s.setConfig("google_error", "needs_reauth")
			s.recordGoogleError("still unauthorized after a token refresh — reconnect Google")
			return &googleAPIError{Status: 401, Body: string(raw)}
		case resp.StatusCode == 429 || resp.StatusCode >= 500:
			if backoffs < len(googleRetryDelays) {
				googleSleep(googleRetryDelays[backoffs])
				backoffs++
				continue
			}
			s.recordGoogleError(fmt.Sprintf("HTTP %d from %s %s (retries exhausted)", resp.StatusCode, method, callURL))
			return &googleAPIError{Status: resp.StatusCode, Body: string(raw)}
		case resp.StatusCode >= 400:
			s.recordGoogleError(fmt.Sprintf("HTTP %d from %s %s: %s", resp.StatusCode, method, callURL, truncate(string(raw), 200)))
			return &googleAPIError{Status: resp.StatusCode, Body: string(raw)}
		}
		s.setConfig("google_last_error", "") // recovery clears the record, like clear_errors!
		s.startGmailWatchRenewer()
		if out != nil {
			return json.Unmarshal(raw, out)
		}
		return nil
	}
}

func truncate(s string, n int) string {
	if len(s) > n {
		return s[:n] + "…"
	}
	return s
}

// gmailNum tolerates Gmail's habit of returning uint64s as JSON strings
// ("historyId":"12345") while our fakes and future APIs may use numbers.
type gmailNum int64

func (g *gmailNum) UnmarshalJSON(b []byte) error {
	v := strings.Trim(string(b), `"`)
	if v == "" || v == "null" {
		*g = 0
		return nil
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return err
	}
	*g = gmailNum(n)
	return nil
}

// ---- inbound: watch + push + history sync -------------------------------------------

// setupGmailWatch registers (or renews) the Gmail push watch — Rails'
// setup_gmail_watch!. Only INBOX is watched: outbound mail is stored by this
// server at send time, so syncing SENT would double-ingest our own relays
// (they carry our Message-IDs only in the stored copy, not in Gmail's).
func (s *Server) setupGmailWatch() error {
	topic := strings.TrimSpace(os.Getenv("GOOGLE_PUBSUB_TOPIC"))
	if topic == "" {
		s.setConfig("google_error", "pubsub_not_configured")
		s.recordGoogleError("pubsub topic not configured — set GOOGLE_PUBSUB_TOPIC and grant gmail-api-push@system.gserviceaccount.com Publisher on it")
		return errors.New("pubsub topic not configured")
	}
	var resp struct {
		HistoryID  gmailNum `json:"historyId"`
		Expiration gmailNum `json:"expiration"`
	}
	err := s.googleCall("POST", googleAPIBase+"/users/me/watch", map[string]any{
		"topicName": topic,
		"labelIds":  []string{"INBOX"},
	}, &resp)
	if err != nil {
		return err
	}
	if s.getConfig("google_error") == "pubsub_not_configured" {
		s.setConfig("google_error", "")
	}
	s.setConfig("google_watch_expiration", strconv.FormatInt(int64(resp.Expiration), 10))
	// The watch response's historyId is the baseline only for a FRESH
	// connection (the callback clears the cursor first). On renewal the stored
	// cursor stays — overwriting it would silently skip anything that arrived
	// since the last sync. (Rails overwrites here; that looks like a bug.)
	if s.getConfig("google_last_history_id") == "" {
		s.setConfig("google_last_history_id", strconv.FormatInt(int64(resp.HistoryID), 10))
	}
	return nil
}

func (s *Server) stopGmailWatch() {
	if s.getConfig("google_refresh_token") == "" {
		return
	}
	// Errors are recorded by googleCall; disconnect proceeds regardless
	// (Rails' stop_gmail_watch! rescue does the same).
	s.googleCall("POST", googleAPIBase+"/users/me/stop", map[string]any{}, nil)
}

// The renewer goroutine can't be started from serve() without editing main.go,
// so it starts lazily — the first Google API success or status poll after boot
// wakes it (a connected team's app polls status from the setup modal; every
// sync/send also arms it). Once per process, like runSnoozeWaker.
var googleRenewOnce sync.Once

func (s *Server) startGmailWatchRenewer() {
	googleRenewOnce.Do(func() { go s.runGmailWatchRenewer() })
}

func (s *Server) runGmailWatchRenewer() {
	for range time.Tick(googleRenewInterval) {
		s.maybeRenewGmailWatch()
	}
}

var gmailRenewMu sync.Mutex

// maybeRenewGmailWatch re-arms the watch when it's inside the renewal window.
// TryLock keeps a 3-second status-poll stampede from stacking renewals.
func (s *Server) maybeRenewGmailWatch() {
	if !gmailRenewMu.TryLock() {
		return
	}
	defer gmailRenewMu.Unlock()
	if !s.gmailConnected() {
		return
	}
	exp, _ := strconv.ParseInt(s.getConfig("google_watch_expiration"), 10, 64)
	if exp == 0 || exp-now() > googleWatchRenewAhead {
		return
	}
	s.setupGmailWatch()
}

var errGmailHistoryGap = errors.New("gmail history gap — reconnect Google to resync")

// handleGmailPush is the Pub/Sub push endpoint. Like the Postmark webhook it
// authenticates with a token in the query string (hash-stored). The envelope's
// historyId is only a doorbell — the sync always walks forward from our own
// stored cursor, so at-least-once delivery and reordering are harmless.
func (s *Server) handleGmailPush(w http.ResponseWriter, r *http.Request) {
	tok := r.URL.Query().Get("token")
	stored := s.getConfig("gmail_push_token_hash")
	if tok == "" || stored == "" || hashToken(tok) != stored {
		http.Error(w, "bad token", http.StatusUnauthorized)
		return
	}
	var env struct {
		Message struct {
			Data string `json:"data"`
		} `json:"message"`
	}
	if !readJSON(w, r, &env) {
		return
	}
	if env.Message.Data != "" {
		if _, err := b64urlDecode(env.Message.Data); err != nil {
			http.Error(w, "bad envelope", http.StatusBadRequest)
			return
		}
	}
	if err := s.syncGmailHistory(); err != nil && !errors.Is(err, errGmailHistoryGap) {
		// Transient trouble: non-2xx makes Pub/Sub redeliver, which is our retry.
		http.Error(w, "sync failed", http.StatusInternalServerError)
		return
	}
	// A history gap still answers 200: redelivery can never repair it, only a
	// reconnect can, and status already says so.
	w.WriteHeader(http.StatusOK)
}

var gmailSyncMu sync.Mutex

// syncGmailHistory pulls everything Gmail added since our stored cursor and
// feeds it through the one real pipeline (ingestInbound dedupes by
// Message-ID). A 404 on the cursor means Gmail expired that history window —
// full stop, recorded, reconnect required (the Rails behaviour).
func (s *Server) syncGmailHistory() error {
	gmailSyncMu.Lock() // concurrent pushes would ingest the same window twice
	defer gmailSyncMu.Unlock()

	start := s.getConfig("google_last_history_id")
	if start == "" {
		s.recordGoogleError("no history baseline — connect (or reconnect) Google first")
		return errors.New("no history baseline")
	}
	newest, _ := strconv.ParseInt(start, 10, 64)
	pageToken := ""
	seen := map[string]bool{}
	for {
		q := url.Values{
			"startHistoryId": {start},
			"historyTypes":   {"messageAdded"},
			"labelId":        {"INBOX"},
		}
		if pageToken != "" {
			q.Set("pageToken", pageToken)
		}
		var hr struct {
			History []struct {
				ID            gmailNum `json:"id"`
				MessagesAdded []struct {
					Message struct {
						ID string `json:"id"`
					} `json:"message"`
				} `json:"messagesAdded"`
			} `json:"history"`
			NextPageToken string   `json:"nextPageToken"`
			HistoryID     gmailNum `json:"historyId"`
		}
		err := s.googleCall("GET", googleAPIBase+"/users/me/history?"+q.Encode(), nil, &hr)
		var apiErr *googleAPIError
		if errors.As(err, &apiErr) && apiErr.Status == 404 {
			s.setConfig("google_error", "history_gap")
			s.recordGoogleError("history baseline too old (HTTP 404) — disconnect and reconnect Google to resync")
			return errGmailHistoryGap
		}
		if err != nil {
			return err
		}
		for _, h := range hr.History {
			for _, add := range h.MessagesAdded {
				id := add.Message.ID
				if id == "" || seen[id] {
					continue
				}
				seen[id] = true
				if err := s.ingestGmailMessage(id); err != nil {
					// Don't advance the cursor past a fetch we couldn't complete:
					// Pub/Sub redelivery retries the window, dedupe eats repeats.
					return err
				}
			}
			if int64(h.ID) > newest {
				newest = int64(h.ID)
			}
		}
		if int64(hr.HistoryID) > newest {
			newest = int64(hr.HistoryID)
		}
		pageToken = hr.NextPageToken
		if pageToken == "" {
			break
		}
	}
	s.setConfig("google_last_history_id", strconv.FormatInt(newest, 10))
	return nil
}

// ingestGmailMessage fetches one message in raw RFC822 form and runs the shared
// pipeline on it — the same transient-plaintext moment as the Postmark webhook,
// with the same rules: never logged, never stored unsealed.
func (s *Server) ingestGmailMessage(id string) error {
	var mr struct {
		Raw string `json:"raw"`
	}
	if err := s.googleCall("GET", googleAPIBase+"/users/me/messages/"+url.PathEscape(id)+"?format=raw", nil, &mr); err != nil {
		return err
	}
	raw, err := b64urlDecode(mr.Raw)
	if err != nil {
		return fmt.Errorf("message %s: bad raw encoding", id)
	}
	e, err := parseGmailRFC822(raw)
	if err != nil {
		// Unparseable mail can't succeed on retry either; record and move on.
		s.recordGoogleError("unparseable message " + id + " skipped")
		return nil
	}
	_, _, _, err = s.ingestInbound(e)
	return err
}

// ---- RFC822 parsing ---------------------------------------------------------------

type gmailHeader interface{ Get(string) string } // mail.Header and textproto.MIMEHeader both qualify

// parseGmailRFC822 turns a raw Gmail message into the pipeline's inboundEmail —
// the shape postmarkInbound.toInboundEmail() produces, including the same
// machine-mail loop-breaker markers.
func parseGmailRFC822(raw []byte) (*inboundEmail, error) {
	msg, err := mail.ReadMessage(bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	dec := &mime.WordDecoder{}
	decodeWord := func(v string) string {
		if d, err := dec.DecodeHeader(v); err == nil {
			return d
		}
		return v
	}
	parseList := func(name string) []emailAddr {
		v := msg.Header.Get(name)
		if v == "" {
			return nil
		}
		addrs, err := mail.ParseAddressList(v)
		if err != nil {
			return nil
		}
		out := make([]emailAddr, 0, len(addrs))
		for _, a := range addrs {
			out = append(out, emailAddr{Email: a.Address, Name: a.Name})
		}
		return out
	}
	e := &inboundEmail{
		MessageID: msg.Header.Get("Message-ID"), // ingestInbound normalizes the <>
		InReplyTo: msg.Header.Get("In-Reply-To"),
		Subject:   decodeWord(msg.Header.Get("Subject")),
		To:        parseList("To"),
		Cc:        parseList("Cc"),
	}
	if refs := msg.Header.Get("References"); refs != "" {
		e.References = strings.Fields(refs)
	}
	if from, err := mail.ParseAddress(msg.Header.Get("From")); err == nil {
		e.From = emailAddr{Email: from.Address, Name: from.Name}
	}
	if d, err := msg.Header.Date(); err == nil {
		e.Date = d
	} else {
		e.Date = time.Now()
	}
	// The Postmark path's loop-breaker set, verbatim, so the autoresponder's
	// suppression rules hold whichever door mail arrives through.
	if v := strings.ToLower(msg.Header.Get("Auto-Submitted")); v != "" && v != "no" {
		e.AutoSubmitted = true
	}
	switch strings.ToLower(msg.Header.Get("Precedence")) {
	case "auto_reply", "bulk", "list", "junk":
		e.AutoSubmitted = true
	}
	if msg.Header.Get("X-Jelly-Autoresponse") != "" || msg.Header.Get("X-Autoreply") != "" {
		e.AutoSubmitted = true
	}
	if msg.Header.Get("X-Jelly-Forwarded") != "" {
		e.Forwarded = true
	}
	if err := gmailCollectPart(e, msg.Header, msg.Body, 0); err != nil {
		return nil, err
	}
	return e, nil
}

// gmailCollectPart walks a MIME tree: first text/plain and text/html become
// the body, named or attachment-disposed parts become attachments. Depth-capped
// against hostile nesting.
func gmailCollectPart(e *inboundEmail, h gmailHeader, body io.Reader, depth int) error {
	if depth > 10 {
		return nil
	}
	ctype := h.Get("Content-Type")
	if ctype == "" {
		ctype = "text/plain; charset=utf-8"
	}
	mediatype, params, err := mime.ParseMediaType(ctype)
	if err != nil {
		mediatype, params = "text/plain", nil
	}
	if strings.HasPrefix(mediatype, "multipart/") {
		boundary := params["boundary"]
		if boundary == "" {
			return nil
		}
		mr := multipart.NewReader(body, boundary)
		for {
			p, err := mr.NextPart()
			if err == io.EOF {
				return nil
			}
			if err != nil {
				return err
			}
			if err := gmailCollectPart(e, p.Header, p, depth+1); err != nil {
				return err
			}
		}
	}
	content, err := gmailDecodeTransfer(h.Get("Content-Transfer-Encoding"), body)
	if err != nil {
		return err
	}
	disp, dparams, _ := mime.ParseMediaType(h.Get("Content-Disposition"))
	filename := dparams["filename"]
	if filename == "" {
		filename = params["name"]
	}
	if disp == "attachment" || filename != "" {
		if d, err := (&mime.WordDecoder{}).DecodeHeader(filename); err == nil && d != "" {
			filename = d
		}
		e.Attachments = append(e.Attachments, inAttachment{Name: filename, Mime: mediatype, Content: content})
		return nil
	}
	// Charsets other than UTF-8/ASCII pass through undecoded — an accepted
	// limitation until a transliteration table earns its keep.
	switch mediatype {
	case "text/plain":
		if e.Text == "" {
			e.Text = string(content)
		}
	case "text/html":
		if e.HTML == "" {
			e.HTML = string(content)
		}
	}
	return nil
}

func gmailDecodeTransfer(encoding string, r io.Reader) ([]byte, error) {
	r = io.LimitReader(r, 35<<20) // same ceiling as the Postmark webhook body
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "base64":
		return io.ReadAll(base64.NewDecoder(base64.StdEncoding, r)) // the decoder skips \r\n
	case "quoted-printable":
		return io.ReadAll(quotedprintable.NewReader(r))
	default: // 7bit, 8bit, binary, empty
		return io.ReadAll(r)
	}
}

// ---- outbound: Gmail API send + relay routing ------------------------------------------

// gmailConnected: a refresh token is on file and Google hasn't told us it's
// dead — GoogleAuth.working, roughly.
func (s *Server) gmailConnected() bool {
	return s.getConfig("google_refresh_token") != "" && s.getConfig("google_error") != "needs_reauth"
}

// relayConfigured is the "can this team send at all?" predicate call sites
// should use instead of `s.postmarkToken != ""` once integrated.
func (s *Server) relayConfigured() bool {
	return s.postmarkToken != "" || s.gmailConnected()
}

// relayEmail routes an outbound message to whichever relay this team has:
// Gmail when connected, else Postmark. send.go/autorespond.go/rules.go keep
// building postmarkOutbound and swap relayPostmark → relayEmail at integration.
// ALL headers pass through on the Gmail path — the machine-mail loop-breakers
// (Auto-Submitted, X-Jelly-*) matter as much there as anywhere.
func (s *Server) relayEmail(p *postmarkOutbound) error {
	if !s.gmailConnected() {
		return s.relayPostmark(p)
	}
	hdrs := make([][2]string, 0, len(p.Headers))
	for _, h := range p.Headers {
		hdrs = append(hdrs, [2]string{h.Name, h.Value})
	}
	return s.gmailSendRaw(p.From, p.To, p.Cc, p.Subject, p.TextBody, p.HtmlBody, hdrs)
}

// sendViaGmail is the typed outbound surface: recipients as send.go's
// emailAddr, threading headers explicit (In-Reply-To = previous message,
// References = the chain oldest-first, angle-bracketed by the caller).
func (s *Server) sendViaGmail(from string, to, cc []emailAddr, subject, text, html, inReplyTo string, references []string) error {
	var hdrs [][2]string
	if inReplyTo != "" {
		hdrs = append(hdrs, [2]string{"In-Reply-To", inReplyTo})
	}
	if len(references) > 0 {
		hdrs = append(hdrs, [2]string{"References", strings.Join(references, " ")})
	}
	return s.gmailSendRaw(from, formatAddrs(to), formatAddrs(cc), subject, text, html, hdrs)
}

// gmailHeaderValue strips CR/LF so member-supplied strings can't smuggle extra
// headers into the raw message we assemble.
func gmailHeaderValue(v string) string {
	return strings.NewReplacer("\r", " ", "\n", " ").Replace(v)
}

// gmailSendRaw assembles a multipart/alternative RFC822 message and POSTs it
// base64url-encoded to users.messages.send — the transit-plaintext moment of
// the Gmail path, same posture as relayPostmark: never logged, never stored.
func (s *Server) gmailSendRaw(from, to, cc, subject, text, html string, headers [][2]string) error {
	var buf bytes.Buffer
	writeHdr := func(name, val string) {
		if val != "" {
			fmt.Fprintf(&buf, "%s: %s\r\n", name, gmailHeaderValue(val))
		}
	}
	writeHdr("From", from)
	writeHdr("To", to)
	writeHdr("Cc", cc)
	writeHdr("Subject", mime.QEncoding.Encode("utf-8", gmailHeaderValue(subject)))
	writeHdr("Date", time.Now().Format(time.RFC1123Z))
	for _, h := range headers {
		writeHdr(h[0], h[1])
	}
	writeHdr("MIME-Version", "1.0")

	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	writeHdr("Content-Type", `multipart/alternative; boundary=`+mw.Boundary())
	buf.WriteString("\r\n")
	part := func(ctype, content string) error {
		if content == "" {
			return nil
		}
		pw, err := mw.CreatePart(textproto.MIMEHeader{
			"Content-Type":              {ctype + `; charset="utf-8"`},
			"Content-Transfer-Encoding": {"quoted-printable"},
		})
		if err != nil {
			return err
		}
		qp := quotedprintable.NewWriter(pw)
		if _, err := qp.Write([]byte(content)); err != nil {
			return err
		}
		return qp.Close()
	}
	if text == "" && html == "" {
		text = " " // an empty message still needs one part
	}
	if err := part("text/plain", text); err != nil {
		return err
	}
	if err := part("text/html", html); err != nil {
		return err
	}
	if err := mw.Close(); err != nil {
		return err
	}
	buf.Write(body.Bytes())
	return s.googleCall("POST", googleAPIBase+"/users/me/messages/send",
		map[string]string{"raw": b64url(buf.Bytes())}, nil)
}
