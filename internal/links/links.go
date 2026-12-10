// Package links is `lchat links run`, the 11ch.at short-link redirector
// (issue #905), plus the short invite links every side shares (short.go). Unlike
// push/home (separate Go modules, separate binaries), this is a subcommand of
// the same lchat binary — there's nothing instance-specific to import, so a
// second module would just be ceremony.
//
// No database, no registry of any kind. A bare request to the apex (someone
// types or clicks plain https://11ch.at/) bounces to the marketing site.
// GET /l/<host> live-checks the target — an SSRF-guarded fetch of its own
// GET /api/version, cached per host — before 302-ing to it; an unreachable or
// non-lchat host just 404s. This is allowlist hygiene, not a security
// boundary: anyone who controls <host> can trivially pass the check by
// serving genuine lchat-shaped JSON there. What actually limits abuse is that
// the target is always visible in the URL itself (not a blind redirect) and
// an unverifiable host never redirects at all (so this can't be driven as a
// generic public URL shortener). See the design discussion on #905 for the
// full reasoning, including why an earlier self-registration draft was
// dropped in favor of this.
//
// The redirect never puts a fragment in Location, so a caller's own
// #l=<token> (the message-permalink fragment, links.go) survives the hop —
// browsers reattach the original request's fragment when the redirect target
// doesn't specify one, verified empirically for #905.
package links

import (
	"crypto/tls"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"lchat/internal/aasa"
	"lchat/internal/buildinfo"
	"lchat/internal/cli"
	"lchat/internal/envvar"
	"lchat/internal/httpjson"
	"lchat/internal/listener"
	"lchat/internal/ratelimit"
	"lchat/internal/unfurl"
)

const (
	linksVerifyFreshTTL = 7 * 24 * time.Hour // a verified host stays good this long before re-checking
	linksVerifyFailTTL  = time.Hour          // an unreachable/non-lchat host is retried sooner
	linksVerifyTimeout  = 5 * time.Second
	linksMarketingURL   = "https://elevenmessenger.com"
	linksCacheSweepAt   = 10000 // sweep stale entries once the cache grows past this (mirrors ratelimit.Limiter)
)

// validLinkHost bounds what we'll ever attempt to dial to a conservative
// hostname shape — not a full RFC 1035 parser, just enough that garbage input
// 404s before any network activity happens. The optional :port exists for
// tests (a real instance is always plain 443, but nothing stops a self-hoster
// running one behind a nonstandard port).
var validLinkHost = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+(:\d{1,5})?$`)

// insecureSkipVerifyCert lets a test stand a self-signed httptest.NewTLSServer
// in for a real instance. Never set outside a test — production always
// validates the candidate host's certificate.
var insecureSkipVerifyCert = false

// newVerifyClient builds the client that fetches a candidate host's
// /api/version. Same SSRF guard as internal/unfurl's ogClient (unfurl.GuardDialControl) —
// a host named in a /l/ path is exactly as attacker-influenced as a
// member-pasted URL. Redirects aren't followed: we only ever trust the exact
// host we were asked to verify. Built fresh per call (verification is rare —
// cached — so this isn't a hot path) so it picks up
// insecureSkipVerifyCert at call time rather than at package init.
func newVerifyClient() *http.Client {
	return &http.Client{
		Timeout: linksVerifyTimeout,
		Transport: &http.Transport{
			DialContext: (&net.Dialer{
				Timeout: linksVerifyTimeout,
				Control: unfurl.GuardDialControl,
			}).DialContext,
			TLSClientConfig:       &tls.Config{InsecureSkipVerify: insecureSkipVerifyCert}, //nolint:gosec // test-only, see the var's doc
			TLSHandshakeTimeout:   linksVerifyTimeout,
			ResponseHeaderTimeout: linksVerifyTimeout,
			DisableKeepAlives:     true,
		},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

// verifyCache remembers whether a host looked like a live lchat instance
// last time we checked, so a redirect is a fast local read on any cache hit —
// bounding the live-check cost to roughly once per host per TTL window rather
// than once per click (see the package doc: this is what makes the whole
// design safe to run with no rate limiting beyond that).
type verifyCache struct {
	mu      sync.Mutex
	entries map[string]cacheEntry
}

type cacheEntry struct {
	ok        bool
	checkedAt time.Time
}

func newVerifyCache() *verifyCache {
	return &verifyCache{entries: map[string]cacheEntry{}}
}

func (c *verifyCache) verify(host string) bool {
	c.mu.Lock()
	if e, ok := c.entries[host]; ok {
		ttl := linksVerifyFailTTL
		if e.ok {
			ttl = linksVerifyFreshTTL
		}
		if time.Since(e.checkedAt) < ttl {
			c.mu.Unlock()
			return e.ok
		}
	}
	c.mu.Unlock()

	ok := probeLchatInstance(host)

	c.mu.Lock()
	if len(c.entries) > linksCacheSweepAt {
		for k, e := range c.entries {
			if time.Since(e.checkedAt) > linksVerifyFreshTTL {
				delete(c.entries, k)
			}
		}
	}
	c.entries[host] = cacheEntry{ok: ok, checkedAt: time.Now()}
	c.mu.Unlock()
	return ok
}

// probeLchatInstance does the actual SSRF-guarded fetch + shape check: does
// this host answer its own /api/version with the fields a real instance always
// sets (internal/messenger/server.go's getVersion)? Weak on purpose — see the package doc on what
// this can and can't defend against.
func probeLchatInstance(host string) bool {
	req, err := http.NewRequest("GET", "https://"+host+"/api/version", nil)
	if err != nil {
		return false
	}
	req.Header.Set("User-Agent", "lchat-links/1.0 (+https://elevenmessenger.com)")
	resp, err := newVerifyClient().Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	var v struct {
		Build   string `json:"build"`
		Version string `json:"version"`
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&v) != nil {
		return false
	}
	return v.Build != "" && v.Version != ""
}

// server holds the redirector's one piece of state (the verify cache)
// plus a light per-IP rate limit on cache-miss attempts — generous for real
// usage, a backstop against a script hammering unverified hosts.
type server struct {
	cache   *verifyCache
	limiter *ratelimit.Limiter
}

func newServer() *server {
	return &server{cache: newVerifyCache(), limiter: ratelimit.New(20, 10.0/60)}
}

func (l *server) handler() http.Handler {
	mux := http.NewServeMux()
	// Lets a tap on an 11ch.at permalink open the app directly instead of
	// Safari — mirrors serveAASA (internal/messenger/server.go) for /join/*, scoped to /l/*.
	mux.HandleFunc("GET /.well-known/apple-app-site-association", serveLinkAASA)
	mux.HandleFunc("GET /l/{host}", l.serveLinkRedirect)
	// The platform's liveness probe (Carloku's contract): registered ahead of
	// the single-segment short-link route, which would otherwise take
	// "healthz" for a space label and redirect it.
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Write([]byte("ok " + buildinfo.Version + "\n"))
	})
	// 🤖 Short invite links (internal/links, docs/short-links.md): the apex's
	// single-segment paths are space labels. The capability document is how
	// an instance learns this apex serves them before it lets clients mint.
	mux.HandleFunc("GET "+shortLinkCapabilityPath, serveShortLinkCapability)
	mux.HandleFunc("GET /{label}", serveShortInviteRedirect)
	// Everything else — most notably the bare apex — has no content of its
	// own here, so send it to the real marketing site.
	mux.HandleFunc("/", serveLinksRoot)
	return mux
}

func serveLinksRoot(w http.ResponseWriter, r *http.Request) {
	http.Redirect(w, r, linksMarketingURL, http.StatusFound)
}

// serveLinkAASA lets a tapped apex link open the app. Two shapes:
//   - /l/* (message permalinks) — the iPhone app only, as before;
//   - a short invite (/<label>#e1.…) — both apps. Matching on the "e1."
//     fragment, not just the path, keeps the bare apex and every other page
//     in the browser; the app's own parser (LChatCore parseJoinLink) is the
//     real gate, and a tap only ever pre-fills its confirm sheet.
//
// One details entry per app id: when an id appears in more than one entry,
// iOS honours only the first.
func serveLinkAASA(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	const invite = `{"/":"/*","#":"e1.*","comment":"short invite links"}`
	fmt.Fprintf(w, `{"applinks":{"details":[{"appIDs":[%q],"components":[%s,{"/":"/l/*"}]},{"appIDs":[%q],"components":[%s]}]}}`,
		aasa.IOSAppID, invite, aasa.MacAppID, invite)
}

// serveShortLinkCapability tells instances (internal/links probeShortLinkApex)
// that this apex redirects short invite links. Versioned by its one field:
// a future link shape bumps it, and instances keep minting the shape they
// know until the apex serves it.
func serveShortLinkCapability(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	fmt.Fprint(w, `{"invites":1}`)
}

// serveShortInviteRedirect sends https://<apex>/<label> to the space's join
// page, https://<label>.<apex>/join/join. The browser re-attaches the
// original #fragment (the invite secret) because Location carries none —
// the same mechanism /l/<host> relies on — so the secret never reaches this
// service or the instance. It is not an open redirect: the target is built,
// never looked up or copied from input — always one sqid-shaped label
// (shortLinkLabelRe) directly under the host this request arrived on, which
// for any real browser is the apex the link named.
//
// No live-check, unlike /l/<host>: the target is always inside our own
// domain, and probing would mark a hibernated space dead while it wakes. A
// label with no space behind it gets the router's unknown-host answer; a
// path that can't be a label gets a page here saying so.
func serveShortInviteRedirect(w http.ResponseWriter, r *http.Request) {
	label := r.PathValue("label")
	apex := strings.ToLower(r.Host)
	if h, _, err := net.SplitHostPort(apex); err == nil {
		apex = h
	}
	if !shortLinkLabelRe.MatchString(label) || !validLinkHost.MatchString(apex) {
		serveShortLinkNotFound(w)
		return
	}
	// no-referrer keeps the apex path out of the space's Referer; no-store so
	// a shared cache never pins a redirect.
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Cache-Control", "no-store")
	http.Redirect(w, r, "https://"+label+"."+apex+"/join/join", http.StatusFound)
}

// shortLinkNotFoundPage is static on purpose: nothing from the request is
// echoed back, so there is nothing to inject.
const shortLinkNotFoundPage = `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>This link doesn't lead anywhere</title>
<style>
body{margin:0;min-height:100vh;display:grid;place-items:center;font:16px/1.5 system-ui,-apple-system,sans-serif;background:#f6f5fb;color:#1d1b26}
main{max-width:26rem;padding:2rem;text-align:center}
h1{font-size:1.4rem;margin:0 0 .5rem}
a{color:#4b2fc4}
@media (prefers-color-scheme:dark){body{background:#15131c;color:#ecebf2}a{color:#c4b8ff}}
</style></head>
<body><main>
<h1>This link doesn't lead anywhere</h1>
<p>It may have been cut short when it was copied. Check you have the whole link, or ask whoever sent it for a new one.</p>
<p><a href="https://elevenmessenger.com">About Eleven</a></p>
</main></body></html>
`

func serveShortLinkNotFound(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
	w.WriteHeader(http.StatusNotFound)
	fmt.Fprint(w, shortLinkNotFoundPage)
}

func (l *server) serveLinkRedirect(w http.ResponseWriter, r *http.Request) {
	host := r.PathValue("host")
	if !validLinkHost.MatchString(host) {
		httpjson.Error(w, http.StatusNotFound, "not found")
		return
	}
	ip, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		ip = r.RemoteAddr
	}
	if !l.limiter.Allow(ip) {
		httpjson.Error(w, http.StatusTooManyRequests, "slow down")
		return
	}
	if !l.cache.verify(host) {
		httpjson.Error(w, http.StatusNotFound, "not found")
		return
	}
	// No fragment here — the caller's own #l=<token> (if any) reattaches
	// automatically; see the package doc.
	http.Redirect(w, r, "https://"+host+"/", http.StatusFound)
}

// RunCmd dispatches `lchat links <command>`, mirroring bot.RunCmd's shape —
// room for a future diagnostic subcommand (e.g. `links check <host>`) without
// a breaking rename of the one that matters today.
func RunCmd(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, `usage: lchat links <command>

commands:
  run   serve the 11ch.at short-link redirector (issue #905)`)
		os.Exit(2)
	}
	switch args[0] {
	case "run":
		run(args[1:])
	default:
		cli.Die("links: unknown command %q", args[0])
	}
}

// run is `lchat links run`.
func run(args []string) {
	fs := flag.NewFlagSet("links", flag.ExitOnError)
	addr := fs.String("addr", envvar.Or("ADDR", ":1748"), "listen address (env: ADDR)")
	socket := fs.String("socket", envvar.Or("LCHAT_SOCKET", ""), "unix socket to serve on instead of -addr (env: LCHAT_SOCKET) — how the router fronts this service")
	// Carloku launches every app with -db; the redirector keeps no state, so
	// it accepts the flag and ignores it rather than exiting on an unknown one.
	_ = fs.String("db", "", "accepted and ignored — the redirector keeps no database (Carloku passes one to every app)")
	_ = fs.Parse(args)

	ln, addrDesc, err := listener.Open(*addr, *socket)
	if err != nil {
		cli.Die("links: %v", err)
	}
	l := newServer()
	log.Printf("links: serving on %s", addrDesc)
	srv := &http.Server{Handler: l.handler(), ReadHeaderTimeout: 10 * time.Second}
	if err := srv.Serve(ln); err != nil {
		log.Fatal(err)
	}
}
