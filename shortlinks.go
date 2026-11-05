// 🤖 Short invite links (docs/short-links.md): an invite to a space at
// <label>.11ch.at is shared as https://11ch.at/<label>#e1.<T> instead of
// https://<label>.11ch.at/join/join#e1.<T>~<name>~<branding key>. The links
// redirector (linkscmd.go) turns the apex path back into the space's join
// page; the #fragment — the invite secret — rides the redirect in the browser
// and never reaches either server.
//
// This file is the server half every side shares: the one shape predicate
// (which hosts have a short form, and what it is), plus the instance's gate —
// an instance only tells its clients to mint short links once the apex
// actually serves them. Clients (invite.js, LChatCore InviteLink.swift,
// internal/client) carry their own copy of the predicate and the apex list,
// all pinned by test/invite-links.vectors.json.
package main

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

// shortLinkApexes are the domains whose links service redirects short invite
// links — production and the dev mesh. Compiled in, not configured, on
// purpose: clients build and expand short links from this same fixed list
// (never from anything the instance server says), so a compromised instance
// can't point the short form — and the secret the browser carries along with
// it — at a domain it controls. The list is part of the vector contract.
var shortLinkApexes = []string{"11ch.at", "dev.11ch.at"}

// shortLinkLabelRe is the space label a short link may name: the provisioner's
// sqid alphabet (cloud.go: lowercase base36, minLength 3), capped well past
// any id we'll mint. Anything else — hyphenated canaries, custom domains —
// keeps its long link. The redirector validates against this same pattern,
// so it can never be steered anywhere but <label>.<its own apex>.
var shortLinkLabelRe = regexp.MustCompile(`^[0-9a-z]{3,32}$`)

// shortLinkCapabilityPath is what an instance probes on the apex to learn the
// links service there redirects invites (served by linkscmd.go). A links
// service from before short links answers it with its marketing redirect,
// which reads as "not live" — so deploying this binary can't start minting
// links the apex doesn't serve yet.
const shortLinkCapabilityPath = "/.well-known/eleven-links"

// splitShortLinkHost reports whether host (a bare hostname — no port; short
// links are https on 443 only) is a single sqid-shaped label directly under a
// short-link apex, returning the pieces. "cnz.11ch.at" → ("cnz", "11ch.at");
// "cnz.dev.11ch.at" → ("cnz", "dev.11ch.at"); "chat.example.com",
// "test-foo.11ch.at" and "a.b.11ch.at" → not short.
func splitShortLinkHost(host string) (label, apex string, ok bool) {
	host = strings.ToLower(host) // no trailing-dot folding: the JS and Swift twins don't either (vectors)
	for _, a := range shortLinkApexes {
		if l, found := strings.CutSuffix(host, "."+a); found && shortLinkLabelRe.MatchString(l) {
			return l, a, true
		}
	}
	return "", "", false
}

// shortInviteBase is the short-link prefix for a space's origin
// ("https://cnz.11ch.at" → "https://11ch.at/cnz"), "" when the origin has no
// short form. The minters append "#" + the invite fragment.
func shortInviteBase(origin string) string {
	rest, ok := strings.CutPrefix(origin, "https://")
	if !ok || strings.ContainsAny(rest, ":/@") {
		return ""
	}
	label, apex, ok := splitShortLinkHost(rest)
	if !ok {
		return ""
	}
	return "https://" + apex + "/" + label
}

// shortLinkGate answers "may clients on this host mint short links?" — yes
// only when the host has a short form AND its apex's links service says it
// redirects invites. The answer is cached per apex (there are two), so the
// probe costs one outbound request per apex per TTL, not one per page load.
type shortLinkGate struct {
	probe func(apex string) bool

	mu      sync.Mutex
	entries map[string]shortLinkGateEntry
}

type shortLinkGateEntry struct {
	live      bool
	checkedAt time.Time
	inflight  bool
}

const (
	shortLinkLiveTTL  = time.Hour       // a live apex is re-confirmed hourly — stopping the links service turns minting off within the hour
	shortLinkDeadTTL  = 5 * time.Minute // a dead/old apex is retried soon, so a fresh deploy turns minting on quickly
	shortLinkProbeMax = 2 * time.Second // the first-ever probe blocks a request, so keep it short
)

func newShortLinkGate(probe func(apex string) bool) *shortLinkGate {
	return &shortLinkGate{probe: probe, entries: map[string]shortLinkGateEntry{}}
}

// instanceShortLinks is the instance's gate. A package var (not a Server
// field) so the many Server{} literals in tests need no wiring, and tests can
// swap the probe.
var instanceShortLinks = newShortLinkGate(probeShortLinkApex)

// enabled reports whether clients reaching this instance at host should mint
// short invite links. Only the very first check per apex blocks (bounded by
// shortLinkProbeMax); after that a stale answer is served while one
// background probe refreshes it.
func (g *shortLinkGate) enabled(host string) bool {
	if _, _, err := net.SplitHostPort(host); err == nil {
		return false // a port means a dev/test listener — never a short-link space
	}
	_, apex, ok := splitShortLinkHost(host)
	if !ok {
		return false
	}
	g.mu.Lock()
	e, seen := g.entries[apex]
	ttl := shortLinkDeadTTL
	if e.live {
		ttl = shortLinkLiveTTL
	}
	if seen && (time.Since(e.checkedAt) < ttl || e.inflight) {
		g.mu.Unlock()
		return e.live
	}
	e.inflight = true
	g.entries[apex] = e
	g.mu.Unlock()

	refresh := func() bool {
		live := g.probe(apex)
		g.mu.Lock()
		g.entries[apex] = shortLinkGateEntry{live: live, checkedAt: time.Now()}
		g.mu.Unlock()
		return live
	}
	if !seen {
		return refresh()
	}
	go refresh()
	return e.live
}

// probeShortLinkApex fetches the apex's capability document. The apex comes
// from the compiled shortLinkApexes list, never from a request, so this isn't
// an SSRF surface. Redirects aren't followed: an old links service answers
// with its marketing redirect, which must read as "not live".
func probeShortLinkApex(apex string) bool {
	return probeShortLinkURL("https://" + apex + shortLinkCapabilityPath)
}

func probeShortLinkURL(u string) bool {
	c := &http.Client{
		Timeout:       shortLinkProbeMax,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	req, err := http.NewRequest("GET", u, nil)
	if err != nil {
		return false
	}
	req.Header.Set("User-Agent", "lchat-instance/1.0 (+https://elevenmessenger.com)")
	resp, err := c.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	var v struct {
		Invites int `json:"invites"`
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 1024)).Decode(&v) != nil {
		return false
	}
	return v.Invites >= 1
}

// shortenSetupLink turns a minted https://<host>/join/setup#<T> into its short
// form, https://<apex>/<label>#e1.<T>, when the host has one and live(host)
// says its apex serves it — for `lchat setup-invite`, whose output a person
// copies by hand. Anything else comes back unchanged. The short form lands on
// /join/join, which treats a setup secret exactly like /join/setup does (the
// invite's own grants_admin decides; the path is cosmetic).
func shortenSetupLink(link string, live func(host string) bool) string {
	u, err := url.Parse(link)
	if err != nil || u.Scheme != "https" || u.Path != "/join/setup" || u.Fragment == "" {
		return link
	}
	base := shortInviteBase("https://" + u.Host)
	if base == "" || !live(u.Host) {
		return link
	}
	return base + "#e1." + strings.TrimPrefix(u.EscapedFragment(), "e1.")
}
