package cloud

// 🤖 Creating a space on Carloku (docs/cloud-on-carloku.md § Create): the
// path every create takes once LCHAT_CARLOKU_PROVISION_TOKEN is set, instead
// of controld on the router box.
//
// The order is: mint the space's secrets in memory, write its settings
// bundle (plain values + sealed secrets, created only if the name is free),
// create the instance bound to that bundle, wait until the space answers
// over its public address, then mint the setup link through that same
// address. Any failure after the bundle write undoes everything it made
// (instance, bundle keys, push token) and the id stays spent.
//
// E2EE is unchanged: the admin token and setup link authorise roster setup,
// never decryption, and Carloku's console only ever sees them sealed. No
// thread, instance or user key is made or seen here.

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	webpush "github.com/SherClockHolmes/webpush-go"

	"lchat/internal/envfile"
	"lchat/internal/envvar"
	"lchat/internal/setupinvite"
	"lchat/internal/tokens"
)

// newCarlokuProvisionFromEnv is the second credential: role `instance`,
// bound to app eleven ("cloud-provision"), for the instance doors. Same
// console, account and app as the plan push's credential.
func newCarlokuProvisionFromEnv(plan *carlokuClient) (*carlokuClient, error) {
	tok := strings.TrimSpace(os.Getenv("LCHAT_CARLOKU_PROVISION_TOKEN"))
	if tok == "" {
		return nil, nil
	}
	if plan == nil {
		// Creating needs both: the bundle write is operate-only.
		return nil, errors.New("LCHAT_CARLOKU_PROVISION_TOKEN is set but LCHAT_CARLOKU_TOKEN (the operate credential that writes bundles) is not")
	}
	c := *plan
	c.token = tok
	c.http = &http.Client{Timeout: 20 * time.Second}
	return &c, nil
}

// carlokuValueOK is whether a plain value survives a Carloku bundle (the
// platform's ValidVarValue: no backslash, quote, newline or NUL).
func carlokuValueOK(v string) bool {
	return !strings.ContainsAny(v, "\n\r\x00\\'\"")
}

// provisionCarloku creates one space on Carloku. Answers in controlCreate's
// shape: 201 {url, setup_link}; 409 {error: host_exists} when the bundle name
// is taken (the caller tries a fresh id); 503 when Carloku has no room;
// anything else is a failure with everything undone.
func (s *server) provisionCarloku(id int64, host, entitlement, name string) (int, map[string]any, error) {
	start := time.Now()
	label := carlokuLabel(host)

	adminToken, err := tokens.New()
	if err != nil {
		return 0, nil, err
	}
	vapidPriv, vapidPub, err := webpush.GenerateVAPIDKeys()
	if err != nil {
		return 0, nil, err
	}
	plain := s.planVars(entitlement, "", 1, 0)
	secrets := map[string]string{
		"LCHAT_ADMIN_TOKEN": adminToken,
		// The space reads its web-push pair from here on first boot; a
		// Carloku box keeps no .vapid file beside the database.
		"LCHAT_VAPID_KEYS": vapidPub + ":" + vapidPriv,
	}
	meterToken := ""
	if s.usageURL != "" {
		if meterToken, err = tokens.New(); err != nil {
			return 0, nil, err
		}
		plain["LCHAT_METER_URL"] = s.usageURL
		secrets["LCHAT_METER_TOKEN"] = meterToken
	}
	nameViaAPI := ""
	if n := envfile.SafeName(name); n != "" {
		if carlokuValueOK(n) {
			plain["LCHAT_GROUP_NAME"] = n
		} else {
			nameViaAPI = n // a quote or backslash: set through the admin API instead
		}
	}
	if tok := s.mintPushToken(host); tok != "" {
		secrets["LCHAT_PUSH_RELAY_TOKEN"] = tok
	}
	// 🤖 Per-step times for the "ready in" line: a create is a handful of
	// remote calls (push relay, console bundle, console instance, then the
	// space's first answer), and "it feels slow" needs to say which one.
	tPush := time.Since(start)

	switch err := s.carloku.createBundle(label, plain, secrets); {
	case errors.Is(err, errCarlokuBundleExists):
		s.revokePushTokens(host)
		log.Printf("cloud: carloku create %s: bundle %q already exists — burning the id", host, label)
		return http.StatusConflict, map[string]any{"error": "host_exists"}, nil
	case err != nil:
		s.revokePushTokens(host)
		return 0, nil, fmt.Errorf("write bundle %s: %w", label, err)
	}
	tBundle := time.Since(start)
	fail := func(instance bool, why error) (int, map[string]any, error) {
		s.undoCarlokuCreate(host, instance)
		log.Printf("cloud: carloku create %s failed, undone: %v", host, why)
		return http.StatusBadGateway, map[string]any{"error": "create_failed", "message": why.Error()}, nil
	}

	switch err := s.carlokuProv.createInstance(host, label, s.carlokuChannel); {
	case errors.Is(err, errCarlokuNoCapacity):
		s.undoCarlokuCreate(host, false)
		log.Printf("cloud: carloku create %s: no capacity on the platform", host)
		return http.StatusServiceUnavailable, map[string]any{"error": "at_capacity"}, nil
	case err != nil:
		return fail(false, fmt.Errorf("create instance: %w", err))
	}
	tInstance := time.Since(start)
	polls, firstAnswer, err := s.waitSpaceReady(host)
	if err != nil {
		return fail(true, err)
	}
	tReady := time.Since(start)
	ready := tReady.Round(100 * time.Millisecond)

	// From here the space is up and stays up: a failed link or name degrades
	// the first run (the admin link still bootstraps), as on the controld path.
	base := s.spaceBase(host)
	link, err := setupinvite.Mint(s.spaceClient(), base, "https://"+host, adminToken)
	if err != nil {
		log.Printf("cloud: %s: setup link mint FAILED: %v", host, err)
		link = ""
	}
	if nameViaAPI != "" {
		if err := s.setSpaceName(base, adminToken, nameViaAPI); err != nil {
			log.Printf("cloud: %s: name through the admin API failed: %v", host, err)
		}
	}
	if meterToken != "" {
		if err := s.db.setMeterTokenHash(id, tokens.Hash(meterToken)); err != nil {
			log.Printf("cloud: meter token record %s: %v (sweep re-mints)", host, err)
		}
	}
	if q, err := strconv.ParseInt(plain["LCHAT_BLOB_QUOTA_BYTES"], 10, 64); err == nil {
		_ = s.db.setQuotaBytes(id, q)
	}
	// ops cloud carloku drill reads this line for the create-to-ready time.
	log.Printf("cloud: carloku create %s ready in %s (setup link %t)", host, ready, link != "")
	r := func(d time.Duration) time.Duration { return d.Round(100 * time.Millisecond) }
	log.Printf("cloud: carloku create %s steps: push token %s, bundle +%s, instance +%s, ready +%s (%d polls; first answer: %s), link +%s",
		host, r(tPush), r(tBundle-tPush), r(tInstance-tBundle), r(tReady-tInstance), polls, firstAnswer, r(time.Since(start)-tReady))
	return http.StatusCreated, map[string]any{"url": "https://" + host, "setup_link": link}, nil
}

// undoCarlokuCreate takes back what a failed create made. Each step is best
// effort and logged: what's left is inert (a record nothing points DNS at,
// sealed values in a bundle no instance reads) and the id is never reused.
func (s *server) undoCarlokuCreate(host string, instance bool) {
	if instance {
		if err := s.carlokuProv.deleteInstance(host); err != nil {
			log.Printf("cloud: carloku undo %s: delete instance: %v", host, err)
		}
	}
	if err := s.carloku.clearBundle(carlokuLabel(host)); err != nil {
		log.Printf("cloud: carloku undo %s: clear bundle: %v", host, err)
	}
	s.revokePushTokens(host)
}

func (s *server) spaceBase(host string) string {
	if s.spaceBaseFor != nil {
		return s.spaceBaseFor(host)
	}
	return "https://" + host
}

func (s *server) spaceClient() *http.Client {
	if s.spaceHTTP != nil {
		return s.spaceHTTP
	}
	return &http.Client{Timeout: 15 * time.Second}
}

// waitSpaceReady polls the space's public /api/version until the platform
// serves it: a 200 carrying x-carlos-version, the header every Carloku box
// adds (so a stale answer from the old router box doesn't count). The first
// request is also the space's first wake.
func (s *server) waitSpaceReady(host string) (polls int, first string, err error) {
	timeout, poll := s.readyTimeout, s.readyPoll
	if timeout <= 0 {
		timeout = 90 * time.Second
	}
	if poll <= 0 {
		poll = 2 * time.Second
	}
	deadline := time.Now().Add(timeout)
	client := s.spaceClient()
	last := "no answer"
	for {
		polls++
		resp, err := client.Get(s.spaceBase(host) + "/api/version")
		if err == nil {
			io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK && resp.Header.Get("X-Carlos-Version") != "" {
				if first == "" {
					first = "ready"
				}
				return polls, first, nil
			}
			last = fmt.Sprintf("HTTP %d", resp.StatusCode)
		} else {
			last = err.Error()
		}
		if first == "" {
			first = last
		}
		if time.Now().After(deadline) {
			return polls, first, fmt.Errorf("not serving on Carloku after %s (last: %s)", timeout, last)
		}
		time.Sleep(poll)
	}
}

// setSpaceName names a fresh space through its admin API, for a name a
// bundle can't carry.
func (s *server) setSpaceName(base, adminToken, name string) error {
	body, _ := json.Marshal(map[string]string{"name": name})
	req, err := http.NewRequest("POST", base+"/api/admin/group", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+adminToken)
	req.Header.Set("Content-Type", "application/json")
	resp, err := s.spaceClient().Do(req)
	if err != nil {
		return err
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return nil
}

// ---- push relay tokens (one per space; Paul, 2026-11-28) ----------------------

// pushRelay mints and revokes per-space relay tokens on the push relay's
// admin API (push/main.go). Tokens are labelled with the space's host, which
// is how a delete finds them again. Empty adminToken = not configured: new
// spaces get no native push until `ops cloud carloku push-backfill`.
type pushRelay struct {
	url        string
	adminToken string
	http       *http.Client
}

func newPushRelayFromEnv() *pushRelay {
	tok := strings.TrimSpace(os.Getenv("LCHAT_PUSH_RELAY_ADMIN_TOKEN"))
	if tok == "" {
		return nil
	}
	return &pushRelay{
		url:        strings.TrimRight(envvar.Or("LCHAT_PUSH_RELAY_URL", "https://push.elevenmessenger.com"), "/"),
		adminToken: tok,
		http:       &http.Client{Timeout: 15 * time.Second},
	}
}

func (p *pushRelay) do(method, path string, body, out any) error {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, p.url+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+p.adminToken)
	resp, err := p.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("push relay %s %s: HTTP %d", method, path, resp.StatusCode)
	}
	if out != nil {
		return json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(out)
	}
	return nil
}

// mintPushToken returns a fresh relay token for host, or "" (logged) when
// the relay isn't configured or can't be reached: push is not worth failing
// a create over, and the backfill verb mends it.
func (s *server) mintPushToken(host string) string {
	if s.push == nil {
		return ""
	}
	var out struct {
		Token string `json:"token"`
	}
	if err := s.push.do("POST", "/api/admin/tokens", map[string]string{"label": host}, &out); err != nil || out.Token == "" {
		log.Printf("cloud: push relay token for %s: %v (no native push until push-backfill)", host, err)
		return ""
	}
	return out.Token
}

// revokePushTokens revokes every relay token labelled host.
func (s *server) revokePushTokens(host string) {
	if s.push == nil {
		return
	}
	var list struct {
		Tokens []struct {
			ID    string `json:"id"`
			Label string `json:"label"`
		} `json:"tokens"`
	}
	if err := s.push.do("GET", "/api/admin/tokens", nil, &list); err != nil {
		log.Printf("cloud: push relay list for %s: %v", host, err)
		return
	}
	for _, t := range list.Tokens {
		if t.Label != host {
			continue
		}
		if err := s.push.do("DELETE", "/api/admin/tokens/"+t.ID, nil, nil); err != nil {
			log.Printf("cloud: push relay revoke %s (%s): %v", host, t.ID, err)
		}
	}
}
