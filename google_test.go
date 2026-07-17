package main

// 🤖 The Google integration against a fake Google (httptest stands in for both
// the token endpoint and the Gmail API — this suite is the only Google these
// paths have ever spoken to). Fixtures are real MIME built with mime/multipart
// so the RFC822 parser is exercised for real, and ingested mail is asserted
// sealed the same way handlers_test.go does.

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net"
	"net/http"
	"net/http/httptest"
	"net/mail"
	"net/textproto"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// gfakeGoogle is the stand-in for googleTokenURL + googleAPIBase: it mints
// tokens, accepts watches, serves history/messages, captures sends, and can be
// told to fail in each of the classified ways.
type gfakeGoogle struct {
	mu                                              sync.Mutex
	tokenCalls, watchCalls, stopCalls, profileCalls int
	historyCalls, msgCalls, sendCalls               int
	fail401, fail429                                int // API failures to serve before succeeding
	invalidGrant                                    bool
	historyGone                                     bool // 404 the history endpoint (expired baseline)
	profileEmail                                    string
	watchHistoryID, watchExpiration                 int64
	hist                                            []gfakeHist
	rawMessages                                     map[string]string // gmail message id → base64url raw RFC822
	sentRaw                                         []string
}

type gfakeHist struct {
	id   int64
	msgs []string
}

func (g *gfakeGoogle) handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		g.mu.Lock()
		defer g.mu.Unlock()
		if r.URL.Path == "/token" {
			g.tokenCalls++
			r.ParseForm()
			if g.invalidGrant {
				w.WriteHeader(400)
				w.Write([]byte(`{"error":"invalid_grant","error_description":"Token has been expired or revoked."}`))
				return
			}
			resp := map[string]any{"access_token": fmt.Sprintf("at-%d", g.tokenCalls), "expires_in": 3600, "token_type": "Bearer"}
			if r.Form.Get("grant_type") == "authorization_code" {
				resp["refresh_token"] = "rt-1"
			}
			json.NewEncoder(w).Encode(resp)
			return
		}
		if g.fail401 > 0 {
			g.fail401--
			w.WriteHeader(401)
			w.Write([]byte(`{"error":{"code":401,"message":"Invalid Credentials"}}`))
			return
		}
		if g.fail429 > 0 {
			g.fail429--
			w.WriteHeader(429)
			w.Write([]byte(`{"error":{"code":429,"message":"Rate limit exceeded"}}`))
			return
		}
		switch {
		case strings.HasSuffix(r.URL.Path, "/users/me/profile"):
			g.profileCalls++
			json.NewEncoder(w).Encode(map[string]string{"emailAddress": g.profileEmail, "historyId": "1"})
		case strings.HasSuffix(r.URL.Path, "/users/me/watch"):
			g.watchCalls++
			// Real Gmail returns these as JSON strings — keep the fake honest.
			json.NewEncoder(w).Encode(map[string]string{
				"historyId":  strconv.FormatInt(g.watchHistoryID, 10),
				"expiration": strconv.FormatInt(g.watchExpiration, 10),
			})
		case strings.HasSuffix(r.URL.Path, "/users/me/stop"):
			g.stopCalls++
			w.WriteHeader(204)
		case strings.HasSuffix(r.URL.Path, "/users/me/messages/send"):
			g.sendCalls++
			var body struct {
				Raw string `json:"raw"`
			}
			json.NewDecoder(r.Body).Decode(&body)
			g.sentRaw = append(g.sentRaw, body.Raw)
			json.NewEncoder(w).Encode(map[string]string{"id": "sent-1"})
		case strings.HasSuffix(r.URL.Path, "/users/me/history"):
			g.historyCalls++
			if g.historyGone {
				w.WriteHeader(404)
				w.Write([]byte(`{"error":{"code":404,"message":"Requested entity was not found."}}`))
				return
			}
			start, _ := strconv.ParseInt(r.URL.Query().Get("startHistoryId"), 10, 64)
			top := start
			var hist []map[string]any
			for _, h := range g.hist {
				if h.id > top {
					top = h.id
				}
				if h.id <= start {
					continue
				}
				adds := []map[string]any{}
				for _, id := range h.msgs {
					adds = append(adds, map[string]any{"message": map[string]any{"id": id, "labelIds": []string{"INBOX"}}})
				}
				hist = append(hist, map[string]any{"id": strconv.FormatInt(h.id, 10), "messagesAdded": adds})
			}
			json.NewEncoder(w).Encode(map[string]any{"history": hist, "historyId": strconv.FormatInt(top, 10)})
		case strings.Contains(r.URL.Path, "/users/me/messages/"):
			g.msgCalls++
			id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
			raw, ok := g.rawMessages[id]
			if !ok {
				w.WriteHeader(404)
				return
			}
			json.NewEncoder(w).Encode(map[string]string{"id": id, "raw": raw})
		default:
			w.WriteHeader(404)
		}
	})
}

// gfakeSetup points the google vars at a fresh fake, shrinks the backoff, and
// sets the OAuth/pubsub env — undone via t.Cleanup like fakePostmark.
func gfakeSetup(t *testing.T) *gfakeGoogle {
	t.Helper()
	g := &gfakeGoogle{
		profileEmail:    "shared@acme.test",
		watchHistoryID:  100,
		watchExpiration: now() + 7*24*3600_000,
		rawMessages:     map[string]string{},
	}
	srv := httptest.NewServer(g.handler())
	t.Cleanup(srv.Close)
	oldTok, oldAPI, oldDelays := googleTokenURL, googleAPIBase, googleRetryDelays
	googleTokenURL = srv.URL + "/token"
	googleAPIBase = srv.URL + "/gmail/v1"
	googleRetryDelays = []time.Duration{time.Millisecond, time.Millisecond}
	t.Cleanup(func() { googleTokenURL, googleAPIBase, googleRetryDelays = oldTok, oldAPI, oldDelays })
	t.Setenv("GOOGLE_CLIENT_ID", "test-client-id")
	t.Setenv("GOOGLE_CLIENT_SECRET", "test-client-secret")
	t.Setenv("GOOGLE_PUBSUB_TOPIC", "projects/test/topics/gmail")
	return g
}

// newGoogleTestServer is newTestServer plus the google routes, merged the way
// handler() will merge them at integration (google mux first, app fallback).
func newGoogleTestServer(t *testing.T) (*httptest.Server, *Server, string, []byte) {
	t.Helper()
	_, s, tok, priv := newTestServer(t)
	gmux := http.NewServeMux()
	s.registerGoogleRoutes(gmux)
	app := s.handler()
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, pattern := gmux.Handler(r); pattern != "" {
			gmux.ServeHTTP(w, r)
			return
		}
		app.ServeHTTP(w, r)
	}))
	t.Cleanup(ts.Close)
	return ts, s, tok, priv
}

// gseedConnected fakes a completed OAuth connect straight into config.
func gseedConnected(t *testing.T, s *Server) {
	t.Helper()
	s.setConfig("google_refresh_token", "rt-seeded")
	s.setConfig("google_access_token", "at-seeded")
	s.setConfig("google_token_expiry", strconv.FormatInt(now()+3600_000, 10))
	s.setConfig("google_email", "shared@acme.test")
	s.setConfig("google_connected_at", strconv.FormatInt(now(), 10))
	s.setConfig("gmail_push_token_hash", hashToken("push-secret"))
}

// gbuildRaw assembles a real RFC822 message: multipart/alternative with a
// quoted-printable text part and a base64 html part (one of each transfer
// encoding), optionally nested in multipart/mixed with an attachment.
func gbuildRaw(t *testing.T, messageID, inReplyTo, fromName, fromEmail, subject, text, htmlBody string, attach *inAttachment) string {
	t.Helper()
	var altBody bytes.Buffer
	alt := multipart.NewWriter(&altBody)
	tw, err := alt.CreatePart(textproto.MIMEHeader{
		"Content-Type":              {`text/plain; charset="utf-8"`},
		"Content-Transfer-Encoding": {"quoted-printable"},
	})
	if err != nil {
		t.Fatal(err)
	}
	qp := quotedprintable.NewWriter(tw)
	qp.Write([]byte(text))
	qp.Close()
	hw, err := alt.CreatePart(textproto.MIMEHeader{
		"Content-Type":              {`text/html; charset="utf-8"`},
		"Content-Transfer-Encoding": {"base64"},
	})
	if err != nil {
		t.Fatal(err)
	}
	hw.Write([]byte(base64.StdEncoding.EncodeToString([]byte(htmlBody))))
	alt.Close()

	outerType := `multipart/alternative; boundary="` + alt.Boundary() + `"`
	outerBody := altBody.Bytes()
	if attach != nil {
		var mixedBody bytes.Buffer
		mixed := multipart.NewWriter(&mixedBody)
		ap, _ := mixed.CreatePart(textproto.MIMEHeader{"Content-Type": {outerType}})
		ap.Write(outerBody)
		fp, _ := mixed.CreatePart(textproto.MIMEHeader{
			"Content-Type":              {attach.Mime},
			"Content-Disposition":       {`attachment; filename="` + attach.Name + `"`},
			"Content-Transfer-Encoding": {"base64"},
		})
		fp.Write([]byte(base64.StdEncoding.EncodeToString(attach.Content)))
		mixed.Close()
		outerType = `multipart/mixed; boundary="` + mixed.Boundary() + `"`
		outerBody = mixedBody.Bytes()
	}

	var msg bytes.Buffer
	fmt.Fprintf(&msg, "Message-ID: <%s>\r\n", messageID)
	if inReplyTo != "" {
		fmt.Fprintf(&msg, "In-Reply-To: <%s>\r\n", inReplyTo)
	}
	fmt.Fprintf(&msg, "From: %s <%s>\r\n", fromName, fromEmail)
	fmt.Fprintf(&msg, "To: Support <support@acme.test>\r\n")
	fmt.Fprintf(&msg, "Subject: %s\r\n", subject)
	fmt.Fprintf(&msg, "Date: Mon, 2 Jun 2025 09:12:45 +0000\r\n")
	fmt.Fprintf(&msg, "MIME-Version: 1.0\r\nContent-Type: %s\r\n\r\n", outerType)
	msg.Write(outerBody)
	return b64url(msg.Bytes())
}

// gpush delivers a Pub/Sub push envelope to the gmail inbound endpoint.
func gpush(t *testing.T, ts *httptest.Server, token string) int {
	t.Helper()
	data := base64.StdEncoding.EncodeToString([]byte(`{"emailAddress":"shared@acme.test","historyId":999999}`))
	payload := fmt.Sprintf(`{"message":{"data":"%s","messageId":"pubsub-1"},"subscription":"projects/test/subscriptions/gmail"}`, data)
	resp, err := http.Post(ts.URL+"/api/inbound/gmail?token="+token, "application/json", strings.NewReader(payload))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

// ---- (a) MX detection ---------------------------------------------------------

func TestDetectEmailHost(t *testing.T) {
	old := lookupMX
	defer func() { lookupMX = old }()
	lookupMX = func(domain string) ([]*net.MX, error) {
		switch domain {
		case "gmail-hosted.test":
			return []*net.MX{{Host: "ASPMX.L.GOOGLE.COM.", Pref: 1}}, nil
		case "googlemail-hosted.test":
			return []*net.MX{{Host: "mx.googlemail.com", Pref: 10}}, nil
		case "elsewhere.test":
			return []*net.MX{{Host: "mail.protonmail.ch."}, {Host: "mailsec.protonmail.ch."}}, nil
		default:
			return nil, errors.New("no such host")
		}
	}
	for domain, want := range map[string]string{
		"gmail-hosted.test":      "google", // trailing dot + upper case tolerated
		"googlemail-hosted.test": "google",
		"elsewhere.test":         "other",
		"nxdomain.test":          "other", // lookup errors degrade to "other", never fail
	} {
		if got := detectEmailHost(domain); got != want {
			t.Errorf("detectEmailHost(%q) = %q, want %q", domain, got, want)
		}
	}
}

func TestEmailSetupDetectEndpoint(t *testing.T) {
	ts, _, tok, _ := newGoogleTestServer(t)
	old := lookupMX
	defer func() { lookupMX = old }()
	lookupMX = func(domain string) ([]*net.MX, error) {
		return []*net.MX{{Host: "aspmx.l.google.com."}}, nil
	}

	resp := postJSON(t, ts.URL+"/api/email-setup/detect", "", map[string]string{"address": "hello@acme.test"})
	if resp.StatusCode != 401 {
		t.Fatalf("detect without auth: %d", resp.StatusCode)
	}
	resp.Body.Close()

	resp = postJSON(t, ts.URL+"/api/email-setup/detect", tok, map[string]string{"address": "Shared Inbox <hello@acme.test>"})
	var out struct {
		Provider   string `json:"provider"`
		Domain     string `json:"domain"`
		WebhookURL string `json:"webhook_url"`
	}
	json.NewDecoder(resp.Body).Decode(&out)
	resp.Body.Close()
	if out.Provider != "google" || out.Domain != "acme.test" {
		t.Fatalf("detect verdict wrong: %+v", out)
	}
	// The Postmark URL pattern names this team's host but never the real token.
	if !strings.Contains(out.WebhookURL, "acme.letsjelly.test/api/inbound/postmark") ||
		!strings.Contains(out.WebhookURL, "<your inbound token>") {
		t.Fatalf("webhook url wrong: %q", out.WebhookURL)
	}

	resp = postJSON(t, ts.URL+"/api/email-setup/detect", tok, map[string]string{"address": "not-an-address"})
	if resp.StatusCode != 400 {
		t.Fatalf("bad address accepted: %d", resp.StatusCode)
	}
	resp.Body.Close()
}

// ---- (b) OAuth callback → tokens stored → watch armed → status reflects it ------

func TestGoogleOAuthCallbackFlow(t *testing.T) {
	g := gfakeSetup(t)
	ts, s, tok, _ := newGoogleTestServer(t)

	var cu struct {
		URL string `json:"url"`
	}
	getJSON(t, ts.URL+"/api/google/connect-url", tok, &cu)
	u, err := url.Parse(cu.URL)
	if err != nil {
		t.Fatal(err)
	}
	q := u.Query()
	if q.Get("access_type") != "offline" || q.Get("prompt") != "consent" ||
		!strings.Contains(q.Get("scope"), "gmail.modify") || !strings.Contains(q.Get("scope"), "gmail.send") {
		t.Fatalf("consent url params wrong: %v", q)
	}
	if q.Get("redirect_uri") != "https://acme.letsjelly.test/api/google/callback" {
		t.Fatalf("redirect_uri: %q", q.Get("redirect_uri"))
	}
	state := q.Get("state")
	if state == "" {
		t.Fatal("no state in consent url")
	}
	if s.getConfig("google_oauth_state_hash") != hashToken(state) {
		t.Fatal("state hash not stored")
	}

	// A forged state must bounce before any token exchange happens.
	resp, _ := http.Get(ts.URL + "/api/google/callback?code=x&state=forged")
	if resp.StatusCode != 403 {
		t.Fatalf("forged state: %d", resp.StatusCode)
	}
	resp.Body.Close()

	resp, _ = http.Get(ts.URL + "/api/google/callback?code=auth-code&state=" + state)
	page, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || !strings.Contains(string(page), "Connected") {
		t.Fatalf("callback: %d %s", resp.StatusCode, page)
	}
	if !strings.Contains(string(page), "/api/inbound/gmail?token=") {
		t.Fatal("connected page did not show the push URL")
	}
	if s.getConfig("google_refresh_token") != "rt-1" {
		t.Fatalf("refresh token not stored: %q", s.getConfig("google_refresh_token"))
	}
	if g.watchCalls != 1 {
		t.Fatalf("watch calls: %d", g.watchCalls)
	}

	// State is single-use.
	resp, _ = http.Get(ts.URL + "/api/google/callback?code=auth-code&state=" + state)
	if resp.StatusCode != 403 {
		t.Fatalf("state reuse: %d", resp.StatusCode)
	}
	resp.Body.Close()

	var st struct {
		Connected       bool   `json:"connected"`
		Email           string `json:"email"`
		WatchExpiration int64  `json:"watch_expiration"`
		LastHistoryID   string `json:"last_history_id"`
		NeedsReauth     bool   `json:"needs_reauth"`
		Error           string `json:"error"`
		PushURL         string `json:"push_url"`
	}
	getJSON(t, ts.URL+"/api/google/status", tok, &st)
	if !st.Connected || st.Email != "shared@acme.test" || st.NeedsReauth || st.Error != "" {
		t.Fatalf("status after connect: %+v", st)
	}
	if st.WatchExpiration != g.watchExpiration || st.LastHistoryID != "100" {
		t.Fatalf("watch state wrong: %+v", st)
	}
	if !strings.Contains(st.PushURL, "/api/inbound/gmail?token=") {
		t.Fatalf("push url missing from status: %+v", st)
	}
	if !s.gmailConnected() || !s.relayConfigured() {
		t.Fatal("connected predicates false after connect")
	}

	// Disconnect (owner passes adminAuth): stop the watch, clear the keys.
	resp = postJSON(t, ts.URL+"/api/google/disconnect", tok, map[string]any{})
	if resp.StatusCode != 200 {
		t.Fatalf("disconnect: %d", resp.StatusCode)
	}
	resp.Body.Close()
	if g.stopCalls != 1 {
		t.Fatalf("stop calls: %d", g.stopCalls)
	}
	if s.getConfig("google_refresh_token") != "" || s.gmailConnected() {
		t.Fatal("disconnect left credentials behind")
	}
	getJSON(t, ts.URL+"/api/google/status", tok, &st)
	if st.Connected {
		t.Fatal("status still connected after disconnect")
	}
}

func TestGmailWatchWithoutPubsubTopic(t *testing.T) {
	g := gfakeSetup(t)
	ts, s, tok, _ := newGoogleTestServer(t)
	gseedConnected(t, s)
	t.Setenv("GOOGLE_PUBSUB_TOPIC", "")

	if err := s.setupGmailWatch(); err == nil {
		t.Fatal("watch without topic should fail")
	}
	if g.watchCalls != 0 {
		t.Fatal("watch was attempted without a topic")
	}
	var st struct {
		Error string `json:"error"`
	}
	getJSON(t, ts.URL+"/api/google/status", tok, &st)
	if st.Error != "pubsub_not_configured" {
		t.Fatalf("status error: %q", st.Error)
	}
}

// ---- (c) token refresh, 401→refresh→retry, invalid_grant → needs_reauth ---------

func TestGoogleTokenRefreshAndInvalidGrant(t *testing.T) {
	g := gfakeSetup(t)
	ts, s, tok, _ := newGoogleTestServer(t)
	gseedConnected(t, s)

	// Expired access token → one refresh, then cached.
	s.setConfig("google_token_expiry", "1")
	at, err := s.googleAccessToken()
	if err != nil || at != "at-1" {
		t.Fatalf("refresh: %q %v", at, err)
	}
	if _, err := s.googleAccessToken(); err != nil || g.tokenCalls != 1 {
		t.Fatalf("fresh token not cached: %d token calls", g.tokenCalls)
	}

	// A 401 mid-call forces one refresh and a single retry.
	g.fail401 = 1
	var prof struct {
		EmailAddress string `json:"emailAddress"`
	}
	if err := s.googleCall("GET", googleAPIBase+"/users/me/profile", nil, &prof); err != nil {
		t.Fatalf("401-refresh-retry failed: %v", err)
	}
	if prof.EmailAddress != "shared@acme.test" || g.tokenCalls != 2 {
		t.Fatalf("after retry: %+v, %d token calls", prof, g.tokenCalls)
	}
	if s.getConfig("google_last_error") != "" {
		t.Fatal("success did not clear the error record")
	}

	// A 401 that survives the refresh means the grant is dead.
	g.fail401 = 2
	s.setConfig("google_token_expiry", "1")
	if err := s.googleCall("GET", googleAPIBase+"/users/me/profile", nil, &prof); err == nil {
		t.Fatal("persistent 401 should fail")
	}
	if s.getConfig("google_error") != "needs_reauth" {
		t.Fatalf("google_error: %q", s.getConfig("google_error"))
	}
	// A working refresh recovers it (Rails' record_recovery! path).
	s.setConfig("google_token_expiry", "1")
	if _, err := s.googleAccessToken(); err != nil {
		t.Fatal(err)
	}
	if s.getConfig("google_error") != "" {
		t.Fatal("recovery did not clear needs_reauth")
	}

	// invalid_grant from the token endpoint: needs_reauth, surfaced in status,
	// and the relay predicate flips off.
	g.invalidGrant = true
	s.setConfig("google_token_expiry", "1")
	if _, err := s.googleAccessToken(); err == nil {
		t.Fatal("invalid_grant should error")
	}
	var st struct {
		Connected   bool `json:"connected"`
		NeedsReauth bool `json:"needs_reauth"`
	}
	getJSON(t, ts.URL+"/api/google/status", tok, &st)
	if !st.Connected || !st.NeedsReauth {
		t.Fatalf("status after invalid_grant: %+v", st)
	}
	if s.gmailConnected() {
		t.Fatal("gmailConnected must be false under needs_reauth")
	}
}

// ---- (d) 429 → backoff → success ------------------------------------------------

func TestGoogleRetryBackoff(t *testing.T) {
	g := gfakeSetup(t)
	_, s, _, _ := newGoogleTestServer(t)
	gseedConnected(t, s)

	// Two 429s then success: three attempts fit the retry budget.
	g.fail429 = 2
	var prof struct {
		EmailAddress string `json:"emailAddress"`
	}
	if err := s.googleCall("GET", googleAPIBase+"/users/me/profile", nil, &prof); err != nil {
		t.Fatalf("retries did not recover: %v", err)
	}
	if g.profileCalls != 1 || prof.EmailAddress != "shared@acme.test" {
		t.Fatalf("after backoff: %d profile calls, %+v", g.profileCalls, prof)
	}
	if s.getConfig("google_last_error") != "" {
		t.Fatal("success left an error recorded")
	}

	// More failures than the budget: permanent, recorded.
	g.fail429 = 5
	err := s.googleCall("GET", googleAPIBase+"/users/me/profile", nil, &prof)
	var apiErr *googleAPIError
	if !errors.As(err, &apiErr) || apiErr.Status != 429 {
		t.Fatalf("exhausted retries: %v", err)
	}
	if g.fail429 != 2 { // 3 attempts consumed exactly
		t.Fatalf("attempt count wrong: %d failures left", g.fail429)
	}
	if !strings.Contains(s.getConfig("google_last_error"), "429") {
		t.Fatalf("permanent error not recorded: %q", s.getConfig("google_last_error"))
	}
}

// ---- (e) push → history → raw fetch → real pipeline (threading, sealing) --------

func TestGmailPushIngestsAndThreads(t *testing.T) {
	g := gfakeSetup(t)
	ts, s, _, priv := newGoogleTestServer(t)
	gseedConnected(t, s)
	s.setConfig("google_last_history_id", "100")

	att := &inAttachment{Name: "site-plan.pdf", Mime: "application/pdf", Content: []byte("%PDF-1.4 fake plan")}
	g.rawMessages["gm1"] = gbuildRaw(t, "g1@ext", "", "Carlos Mendez", "carlos@construccion.test",
		"New hammer?", "Is there a new model?", "<p>Is there a <b>new model</b>?</p>", att)
	g.hist = []gfakeHist{{id: 101, msgs: []string{"gm1"}}}

	if code := gpush(t, ts, "wrong-token"); code != 401 {
		t.Fatalf("bad push token: %d", code)
	}
	if code := gpush(t, ts, "push-secret"); code != 200 {
		t.Fatalf("push: %d", code)
	}

	var convCount, msgCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&msgCount)
	if convCount != 1 || msgCount != 1 {
		t.Fatalf("after push: %d conversations, %d messages", convCount, msgCount)
	}
	if got := s.getConfig("google_last_history_id"); got != "101" {
		t.Fatalf("history id did not advance: %q", got)
	}

	// The stored message is sealed, opens with the team key, and carries the
	// parsed MIME: qp-decoded text, base64-decoded html, decoded attachment.
	var sealed string
	s.db.QueryRow(`SELECT sealed FROM messages WHERE message_id='g1@ext'`).Scan(&sealed)
	if sealed == "" || strings.Contains(sealed, "hammer") {
		t.Fatal("message missing or stored in plaintext")
	}
	pt, err := openSealed(priv, sealed)
	if err != nil {
		t.Fatal(err)
	}
	var body sealedMessage
	json.Unmarshal(pt, &body)
	if body.From.Email != "carlos@construccion.test" || body.From.Name != "Carlos Mendez" {
		t.Fatalf("from wrong: %+v", body.From)
	}
	if body.Text != "Is there a new model?" || !strings.Contains(body.HTML, "<b>new model</b>") {
		t.Fatalf("bodies wrong: text=%q html=%q", body.Text, body.HTML)
	}
	if len(body.Attachments) != 1 || body.Attachments[0].Name != "site-plan.pdf" {
		t.Fatalf("attachments wrong: %+v", body.Attachments)
	}
	var attSealed []byte
	s.db.QueryRow(`SELECT sealed_bytes FROM attachments WHERE id=?`, body.Attachments[0].ID).Scan(&attSealed)
	if attPT, err := openSealed(priv, string(attSealed)); err != nil || string(attPT) != "%PDF-1.4 fake plan" {
		t.Fatalf("attachment bytes wrong: %v %q", err, attPT)
	}
	var contactN int
	s.db.QueryRow(`SELECT COUNT(*) FROM contacts WHERE email='carlos@construccion.test'`).Scan(&contactN)
	if contactN != 1 {
		t.Fatal("contact not created")
	}

	// A reply fixture with In-Reply-To threads into the same conversation.
	g.rawMessages["gm2"] = gbuildRaw(t, "g2@ext", "g1@ext", "Carlos Mendez", "carlos@construccion.test",
		"Re: New hammer?", "any news?", "<p>any news?</p>", nil)
	g.hist = append(g.hist, gfakeHist{id: 102, msgs: []string{"gm2"}})
	if code := gpush(t, ts, "push-secret"); code != 200 {
		t.Fatal("second push failed")
	}
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&msgCount)
	if convCount != 1 || msgCount != 2 {
		t.Fatalf("reply did not thread: %d conversations, %d messages", convCount, msgCount)
	}
	if got := s.getConfig("google_last_history_id"); got != "102" {
		t.Fatalf("history id after reply: %q", got)
	}

	// Pub/Sub redelivery is a no-op (cursor already past, dedupe backstops).
	if code := gpush(t, ts, "push-secret"); code != 200 {
		t.Fatal("redelivery failed")
	}
	s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&msgCount)
	if msgCount != 2 {
		t.Fatalf("redelivery duplicated mail: %d messages", msgCount)
	}

	// An expired history baseline is a full stop: 200 (redelivery can't fix
	// it), error recorded for status, cursor untouched.
	g.historyGone = true
	if code := gpush(t, ts, "push-secret"); code != 200 {
		t.Fatalf("gap push: %d", code)
	}
	if s.getConfig("google_error") != "history_gap" {
		t.Fatalf("gap not recorded: %q", s.getConfig("google_error"))
	}
	if got := s.getConfig("google_last_history_id"); got != "102" {
		t.Fatalf("gap moved the cursor: %q", got)
	}
}

// ---- watch renewal ---------------------------------------------------------------

func TestGmailWatchRenewal(t *testing.T) {
	g := gfakeSetup(t)
	_, s, _, _ := newGoogleTestServer(t)
	gseedConnected(t, s)
	s.setConfig("google_last_history_id", "100")

	// Far-future expiry: nothing to do.
	s.setConfig("google_watch_expiration", strconv.FormatInt(now()+7*24*3600_000, 10))
	s.maybeRenewGmailWatch()
	if g.watchCalls != 0 {
		t.Fatal("renewed a healthy watch")
	}

	// Inside the 48h window: renew, refresh the expiry, keep the sync cursor.
	s.setConfig("google_watch_expiration", strconv.FormatInt(now()+3600_000, 10))
	s.maybeRenewGmailWatch()
	if g.watchCalls != 1 {
		t.Fatalf("watch calls: %d", g.watchCalls)
	}
	exp, _ := strconv.ParseInt(s.getConfig("google_watch_expiration"), 10, 64)
	if exp != g.watchExpiration {
		t.Fatalf("expiration not refreshed: %d", exp)
	}
	if s.getConfig("google_last_history_id") != "100" {
		t.Fatal("renewal clobbered the history cursor")
	}
}

// ---- (f) sendViaGmail builds correct raw MIME --------------------------------------

func TestSendViaGmailBuildsRawMIME(t *testing.T) {
	g := gfakeSetup(t)
	_, s, _, _ := newGoogleTestServer(t)
	gseedConnected(t, s)

	err := s.sendViaGmail(
		"Sarah Chen (Support) <support@acme.test>",
		[]emailAddr{{Email: "carlos@construccion.test", Name: "Carlos Mendez"}},
		[]emailAddr{{Email: "cc@elsewhere.test"}},
		"Re: Hammer", "Soon!", "<p>Soon — promise!</p>",
		"<r1@ext>", []string{"<r0@ext>", "<r1@ext>"})
	if err != nil {
		t.Fatal(err)
	}
	if g.sendCalls != 1 {
		t.Fatalf("send calls: %d", g.sendCalls)
	}

	raw, err := b64urlDecode(g.sentRaw[0])
	if err != nil {
		t.Fatal(err)
	}
	msg, err := mail.ReadMessage(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("built raw unparseable: %v", err)
	}
	for header, want := range map[string]string{
		"From":        "Sarah Chen (Support) <support@acme.test>",
		"To":          "Carlos Mendez <carlos@construccion.test>",
		"Cc":          "cc@elsewhere.test",
		"Subject":     "Re: Hammer",
		"In-Reply-To": "<r1@ext>",
		"References":  "<r0@ext> <r1@ext>",
	} {
		if got := msg.Header.Get(header); got != want {
			t.Errorf("%s: %q, want %q", header, got, want)
		}
	}
	mediatype, params, err := mime.ParseMediaType(msg.Header.Get("Content-Type"))
	if err != nil || mediatype != "multipart/alternative" {
		t.Fatalf("content type: %q %v", mediatype, err)
	}
	// The wire form must be quoted-printable (multipart.Reader hides that
	// header and decodes transparently, so assert it on the raw bytes).
	if !strings.Contains(string(raw), "Content-Transfer-Encoding: quoted-printable") {
		t.Fatal("parts not quoted-printable on the wire")
	}
	parts := map[string]string{}
	mr := multipart.NewReader(msg.Body, params["boundary"])
	for {
		p, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		ptype, _, _ := mime.ParseMediaType(p.Header.Get("Content-Type"))
		content, err := io.ReadAll(p) // already transfer-decoded by multipart
		if err != nil {
			t.Fatal(err)
		}
		parts[ptype] = string(content)
	}
	if parts["text/plain"] != "Soon!" || parts["text/html"] != "<p>Soon — promise!</p>" {
		t.Fatalf("parts wrong: %+v", parts)
	}
}

// ---- (g) relayEmail routing --------------------------------------------------------

func TestRelayEmailRouting(t *testing.T) {
	g := gfakeSetup(t)
	_, s, _, _ := newGoogleTestServer(t)

	if s.relayConfigured() {
		t.Fatal("fresh server claims a relay")
	}
	captured := fakePostmark(t, s) // sets postmarkToken
	if !s.relayConfigured() {
		t.Fatal("postmark token should configure relay")
	}

	p := &postmarkOutbound{
		From: "Support <support@acme.test>", To: "carlos@construccion.test",
		Subject: "Hi", TextBody: "hello", HtmlBody: "<p>hello</p>",
	}
	addHeader(p, "In-Reply-To", "<r1@ext>")
	addHeader(p, "X-Jelly-Autoresponse", "true")

	// Not connected → Postmark.
	if err := s.relayEmail(p); err != nil {
		t.Fatal(err)
	}
	if len(*captured) != 1 || g.sendCalls != 0 {
		t.Fatalf("route without gmail: postmark=%d gmail=%d", len(*captured), g.sendCalls)
	}

	// Connected → Gmail, with every header (loop-breakers included) surviving.
	gseedConnected(t, s)
	if err := s.relayEmail(p); err != nil {
		t.Fatal(err)
	}
	if len(*captured) != 1 || g.sendCalls != 1 {
		t.Fatalf("route with gmail: postmark=%d gmail=%d", len(*captured), g.sendCalls)
	}
	raw, _ := b64urlDecode(g.sentRaw[0])
	msg, err := mail.ReadMessage(bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	if msg.Header.Get("In-Reply-To") != "<r1@ext>" || msg.Header.Get("X-Jelly-Autoresponse") != "true" {
		t.Fatalf("headers dropped on the gmail path: in-reply-to=%q x-jelly=%q",
			msg.Header.Get("In-Reply-To"), msg.Header.Get("X-Jelly-Autoresponse"))
	}

	// needs_reauth flips routing back to Postmark rather than failing sends.
	s.setConfig("google_error", "needs_reauth")
	if err := s.relayEmail(p); err != nil {
		t.Fatal(err)
	}
	if len(*captured) != 2 || g.sendCalls != 1 {
		t.Fatalf("route under needs_reauth: postmark=%d gmail=%d", len(*captured), g.sendCalls)
	}
}
