package main

// 🤖 Request an invite: the website's "Request an invite" form posts here,
// and home hands the address to correomona (amadan.net/correomona), the
// mailing-list manager that holds the invite list. Home is only the front
// door: it checks the form, makes ONE server-to-server intake call, and
// answers the browser with a 303 to the URL correomona returns. Everything
// after that (the consent page, the double opt-in, the invite mail, the
// leave link) is correomona's, on correomona's own host.
//
// Why home and not the website: the website is static, and the intake call
// carries a bearer key that must never reach a browser. Home already runs as
// a Go service on the same domain family, so the handler costs a few dozen
// lines rather than a new service.
//
// What home sees: the address, the optional name and the group-kind key,
// for the length of one request. It stores none of them and never logs the
// address or the key, only the outcome and correomona's status code.
//
// Contract: correomona docs/movement-integration.md — POST {url}/api/intake,
// Bearer key, JSON {source, email, name, segment, return_url}; 200 answers
// {"url": "{url}/join/<nonce>"}. Every failure (bad form, honeypot,
// correomona refusing or down) answers the browser the same way: a 303 to
// the website's sorry page, so the response never says why.
//
// Abuse control: the per-IP rate limiter every open endpoint here shares, a
// honeypot field, and an address syntax check. No proof of work: home's
// hashcash (pow.go) needs JavaScript to burn the nonce, and this form must
// work as a plain HTML post. Correomona's double opt-in means a forged
// request can at most send one confirmation mail the recipient ignores.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/mail"
	"strings"
	"time"
	"unicode"
)

const (
	defaultInviteSource    = "elevenmessenger-website"
	defaultInviteReturnURL = "https://elevenmessenger.com/request-invite/"
	defaultInviteSorryURL  = "https://elevenmessenger.com/request-invite/?sorry=1"
	// inviteFormLimit bounds the form body: an address, a name, a kind key
	// and an empty honeypot fit comfortably.
	inviteFormLimit = 8 << 10
	inviteNameMax   = 100
)

// inviteSegments maps the form's `kind` to correomona's segment key, which
// its audience picker groups by. Anything else lands in "other".
var inviteSegments = map[string]string{
	"team":      "team",
	"community": "community",
	"family":    "family",
	"other":     "other",
}

// correomonaIntake is the configured invite list. nil = feature off.
type correomonaIntake struct {
	url       string // the team instance's public origin, no trailing slash
	key       string // the Source's bearer key: never logged, never sent to a browser
	source    string
	returnURL string
	sorryURL  string
	client    *http.Client
	// retryWait spaces the retries after a transport failure or a 5xx.
	retryWait time.Duration
}

// newCorreomonaIntake builds the intake client from its settings. URL and
// key come as a pair: both empty means the feature is off (nil, nil); one
// without the other is a misconfiguration.
func newCorreomonaIntake(url, key, source, returnURL, sorryURL string) (*correomonaIntake, error) {
	url = strings.TrimRight(strings.TrimSpace(url), "/")
	key = strings.TrimSpace(key)
	if url == "" && key == "" {
		return nil, nil
	}
	if url == "" || key == "" {
		return nil, errors.New("request-invite needs LCHAT_CORREOMONA_INTAKE_URL and LCHAT_CORREOMONA_INTAKE_KEY together (or neither)")
	}
	if !strings.HasPrefix(url, "https://") && !strings.HasPrefix(url, "http://localhost") && !strings.HasPrefix(url, "http://127.0.0.1") {
		return nil, fmt.Errorf("LCHAT_CORREOMONA_INTAKE_URL must be https (got %q)", url)
	}
	if source == "" {
		source = defaultInviteSource
	}
	if returnURL == "" {
		returnURL = defaultInviteReturnURL
	}
	if sorryURL == "" {
		sorryURL = defaultInviteSorryURL
	}
	return &correomonaIntake{
		url: url, key: key, source: source, returnURL: returnURL, sorryURL: sorryURL,
		client:    &http.Client{Timeout: 10 * time.Second},
		retryWait: 400 * time.Millisecond,
	}, nil
}

// errIntakeRetryable marks a transport failure or a 5xx: worth another try.
var errIntakeRetryable = errors.New("intake: correomona unavailable")

// propose sends one intake and returns the holding page's URL. The returned
// error carries a status code at most, never the address or the key.
func (c *correomonaIntake) propose(ctx context.Context, email, name, segment string) (string, int, error) {
	body, _ := json.Marshal(map[string]string{
		"source":     c.source,
		"email":      email,
		"name":       name,
		"segment":    segment,
		"return_url": c.returnURL,
	})
	var lastStatus int
	for attempt := 0; attempt < 3; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return "", lastStatus, ctx.Err()
			case <-time.After(time.Duration(attempt) * c.retryWait):
			}
		}
		url, status, err := c.once(ctx, body)
		lastStatus = status
		if !errors.Is(err, errIntakeRetryable) {
			return url, status, err
		}
	}
	return "", lastStatus, errIntakeRetryable
}

func (c *correomonaIntake) once(ctx context.Context, body []byte) (string, int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url+"/api/intake", bytes.NewReader(body))
	if err != nil {
		return "", 0, errors.New("intake: build request")
	}
	req.Header.Set("Authorization", "Bearer "+c.key)
	req.Header.Set("Content-Type", "application/json")
	res, err := c.client.Do(req)
	if err != nil {
		return "", 0, errIntakeRetryable
	}
	defer res.Body.Close()
	if res.StatusCode >= 500 {
		io.Copy(io.Discard, io.LimitReader(res.Body, 64<<10))
		return "", res.StatusCode, errIntakeRetryable
	}
	if res.StatusCode != http.StatusOK {
		return "", res.StatusCode, fmt.Errorf("intake: refused (%d)", res.StatusCode)
	}
	var out struct {
		URL string `json:"url"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 64<<10)).Decode(&out); err != nil {
		return "", res.StatusCode, errors.New("intake: unreadable answer")
	}
	// The browser is about to be sent wherever this says, so it must be
	// correomona's own holding page and nothing else.
	if !strings.HasPrefix(out.URL, c.url+"/join/") || strings.ContainsAny(out.URL, "\r\n") {
		return "", res.StatusCode, errors.New("intake: unexpected answer")
	}
	return out.URL, res.StatusCode, nil
}

// requestInviteHandler is POST /api/request-invite, a plain form post from
// the website. Success and failure are both 303s; only the target differs.
func (s *Server) requestInviteHandler(w http.ResponseWriter, r *http.Request) {
	c := s.inviteList
	if c == nil {
		http.NotFound(w, r)
		return
	}
	sorry := func(outcome string, status int) {
		log.Printf("request-invite: %s (status %d)", outcome, status)
		http.Redirect(w, r, c.sorryURL, http.StatusSeeOther)
	}
	r.Body = http.MaxBytesReader(w, r.Body, inviteFormLimit)
	if err := r.ParseForm(); err != nil {
		sorry("unreadable form", 0)
		return
	}
	// The honeypot is hidden from people (and from screen readers); only a
	// form-filling bot types into it.
	if r.PostForm.Get("website") != "" {
		sorry("honeypot", 0)
		return
	}
	email, ok := inviteEmail(r.PostForm.Get("email"))
	if !ok {
		sorry("bad address", 0)
		return
	}
	name := inviteName(r.PostForm.Get("name"))
	segment, ok := inviteSegments[strings.ToLower(strings.TrimSpace(r.PostForm.Get("kind")))]
	if !ok {
		segment = "other"
	}
	joinURL, status, err := c.propose(r.Context(), email, name, segment)
	if err != nil {
		sorry(err.Error(), status)
		return
	}
	log.Printf("request-invite: proposed (status %d)", status)
	http.Redirect(w, r, joinURL, http.StatusSeeOther)
}

// inviteEmail accepts one bare address (no display name, no list) of a sane
// length with a dotted domain. Correomona normalises it on its side.
func inviteEmail(raw string) (string, bool) {
	addr := strings.TrimSpace(raw)
	if addr == "" || len(addr) > 254 {
		return "", false
	}
	parsed, err := mail.ParseAddress(addr)
	if err != nil || parsed.Address != addr || parsed.Name != "" {
		return "", false
	}
	at := strings.LastIndexByte(addr, '@')
	if at < 1 || !strings.Contains(addr[at+1:], ".") {
		return "", false
	}
	return addr, true
}

// inviteName trims, drops control characters, and caps the length.
func inviteName(raw string) string {
	name := strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, strings.TrimSpace(raw))
	if rs := []rune(name); len(rs) > inviteNameMax {
		name = string(rs[:inviteNameMax])
	}
	return strings.TrimSpace(name)
}
