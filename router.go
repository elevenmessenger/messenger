package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/signal"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/crypto/acme/autocert"
)

// router is the multi-instance front door: it terminates TLS (autocert) and
// reverse-proxies each configured host to its backend's unix socket. The
// host→backend map is swapped atomically, so reloads and zero-downtime deploys
// never drop a live connection. See docs/instance-router.md.
// backend is the proxy pair for one host: the app itself, plus the optional
// webhook-ingest sidecar that takes only /hooks/* (issue #610). Splitting at
// the router keeps the (plaintext) webhook traffic out of the instance
// process entirely — the instance still never sees anything but ciphertext.
type backend struct {
	app   *httputil.ReverseProxy
	hooks *httputil.ReverseProxy
}

type router struct {
	reg       *Registry
	upstreams atomic.Pointer[map[string]backend]
	// fallbackURL, when set, is where requests for unknown hosts are redirected
	// (e.g. the apex marketing site) instead of a bare 404 — a wildcard DNS
	// record then makes typo'd or retired subdomains land somewhere useful. Note
	// the limit: over HTTPS this only helps hosts that still HAVE a cert (e.g. a
	// removed instance); a never-served host fails the TLS handshake first,
	// because HostPolicy refuses to mint certs for unknown hosts (anything else
	// would let strangers burn the ACME rate limit). The :80 path always works.
	fallbackURL string
}

func newRouter(reg *Registry) (*router, error) {
	rt := &router{reg: reg}
	if err := rt.reload(); err != nil {
		return nil, err
	}
	return rt, nil
}

// reload rebuilds the host→backend map from the registry and swaps it in
// atomically. Safe to call while serving.
func (rt *router) reload() error {
	routes, err := rt.reg.list()
	if err != nil {
		return err
	}
	m := make(map[string]backend, len(routes))
	for _, t := range routes {
		// Only serve ready routes: a 'creating'/'failed' entry has no working
		// backend, so proxying it (and minting a cert for it) would just stall → 502.
		if t.Socket == "" || t.Status != "ready" {
			continue
		}
		b := backend{app: unixProxy(t.Socket)}
		if t.HooksSocket != "" {
			b.hooks = unixProxy(t.HooksSocket)
		}
		m[t.Host] = b
	}
	rt.upstreams.Store(&m)
	return nil
}

func (rt *router) current() map[string]backend {
	if p := rt.upstreams.Load(); p != nil {
		return *p
	}
	return nil
}

// allowed reports whether host is configured — used as the autocert HostPolicy,
// so a certificate is only ever requested for a host we actually serve.
func (rt *router) allowed(host string) bool {
	_, ok := rt.current()[host]
	return ok
}

func (rt *router) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	host := r.Host
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	b, ok := rt.current()[host]
	if !ok {
		rt.unknownHost(w, r)
		return
	}
	// /hooks/* goes to the host's webhook-ingest sidecar when one is configured;
	// a host without one falls through to the app (which 404s), so behaviour for
	// existing hosts is unchanged.
	if b.hooks != nil && (r.URL.Path == "/hooks" || strings.HasPrefix(r.URL.Path, "/hooks/")) {
		b.hooks.ServeHTTP(w, r)
		return
	}
	b.app.ServeHTTP(w, r)
}

// unknownHost answers a request for a host we don't serve: a redirect to the
// fallback (302 — a typo'd host must not be cached as permanently moved), or
// the classic 404 when no fallback is configured.
func (rt *router) unknownHost(w http.ResponseWriter, r *http.Request) {
	if rt.fallbackURL != "" {
		http.Redirect(w, r, rt.fallbackURL, http.StatusFound)
		return
	}
	http.Error(w, "unknown host", http.StatusNotFound)
}

// unixProxy reverse-proxies to a backend listening on a unix socket, preserving
// the client's Host header (so the backend sees the real hostname) and passing
// WebSocket upgrades straight through.
func unixProxy(socketPath string) *httputil.ReverseProxy {
	dialer := &net.Dialer{}
	return &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetXForwarded()
			pr.Out.URL.Scheme = "http"
			pr.Out.URL.Host = "lchat" // placeholder; the unix dialer ignores it
			pr.Out.Host = pr.In.Host  // backend sees the real hostname
		},
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dialUnixWithRetry(ctx, dialer, socketPath)
			},
			// Bound idle keep-alives so proxies replaced on reload don't leak their
			// pooled connections + reader goroutines on the long-running router.
			MaxIdleConns:    32,
			IdleConnTimeout: 90 * time.Second,
		},
	}
}

// dialUnixWithRetry masks the brief gap during an instance restart: while the old
// process has exited and the new one hasn't rebound the socket, dials fail with
// ENOENT/ECONNREFUSED. Retry those for a short window so no in-flight request is
// dropped; any other error fails fast. The window must exceed a deploy's
// socket-absent gap — the instance drain (10s in main.go) plus rebind — so an
// in-flight request is never 502'd mid-deploy; a sustained-down backend hangs this
// long before 502 (rare: systemd Restart=always makes "down" transient). True
// blue/green would remove the gap entirely (see docs/instance-router.md).
func dialUnixWithRetry(ctx context.Context, d *net.Dialer, socketPath string) (net.Conn, error) {
	const window = 13 * time.Second
	deadline := time.Now().Add(window)
	for {
		conn, err := d.DialContext(ctx, "unix", socketPath)
		if err == nil {
			return conn, nil
		}
		if ctx.Err() != nil || !isRetryableDialErr(err) || time.Now().After(deadline) {
			return nil, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func isRetryableDialErr(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.ENOENT)
}

// runRouter is the `lchat router` subcommand: the shared front door for every
// instance and sibling service on the box.
func runRouter(args []string) {
	fs := flag.NewFlagSet("router", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path (env: LCHAT_REGISTRY)")
	acmeCache := fs.String("acme-cache", envOr("LCHAT_ACME_CACHE", "/data/acme"), "autocert certificate cache dir (env: LCHAT_ACME_CACHE)")
	httpsAddr := fs.String("https", envOr("LCHAT_HTTPS_ADDR", ":443"), "HTTPS listen address")
	httpAddr := fs.String("http", envOr("LCHAT_HTTP_ADDR", ":80"), "HTTP listen address (ACME HTTP-01 challenge + redirect to https)")
	fallbackURL := fs.String("fallback-url", os.Getenv("LCHAT_FALLBACK_URL"),
		"redirect requests for unknown hosts here, e.g. https://elevenmessenger.com (env: LCHAT_FALLBACK_URL); empty keeps the plain 404")
	wildcardDomains := fs.String("wildcard-domains", envOr("LCHAT_WILDCARD_DOMAINS", ""),
		"comma-separated base domains to serve a *.domain wildcard cert for, obtained via ACME DNS-01 (env: LCHAT_WILDCARD_DOMAINS; needs LCHAT_DNSIMPLE_TOKEN)")
	devHTTP := fs.String("dev-http", os.Getenv("LCHAT_ROUTER_DEV_HTTP"),
		"serve plain HTTP on this address INSTEAD of TLS+ACME — local development only, never in production (env: LCHAT_ROUTER_DEV_HTTP)")
	_ = fs.Parse(args)

	reg, err := openRegistry(*registryPath)
	if err != nil {
		log.Fatalf("router: open registry %s: %v", *registryPath, err)
	}
	rt, err := newRouter(reg)
	if err != nil {
		log.Fatalf("router: load routes: %v", err)
	}
	rt.fallbackURL = *fallbackURL

	// Local development only: serve the real routing handler (host dispatch,
	// /hooks/* split, reload-on-SIGHUP) over plain HTTP, skipping TLS/ACME
	// entirely — no public DNS or certs on a laptop. Everything below this
	// block is the production TLS front door.
	if *devHTTP != "" {
		sighup := make(chan os.Signal, 1)
		signal.Notify(sighup, syscall.SIGHUP)
		go func() {
			for range sighup {
				if err := rt.reload(); err != nil {
					log.Printf("router: reload failed: %v", err)
					continue
				}
				log.Printf("router: reloaded (%d route(s))", len(rt.current()))
			}
		}()
		srv := &http.Server{Addr: *devHTTP, Handler: rt, ReadHeaderTimeout: 10 * time.Second}
		go func() {
			log.Printf("router: DEV MODE — plain HTTP on %s (no TLS, no ACME), %d route(s), registry %s",
				*devHTTP, len(rt.current()), *registryPath)
			if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
				log.Fatalf("router: dev listener %s: %v", *devHTTP, err)
			}
		}()
		stop := make(chan os.Signal, 1)
		signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
		<-stop
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
		return
	}

	m := &autocert.Manager{
		Prompt: autocert.AcceptTOS,
		Cache:  autocert.DirCache(*acmeCache),
		HostPolicy: func(_ context.Context, host string) error {
			if rt.allowed(host) {
				return nil
			}
			return fmt.Errorf("acme: host %q not in registry", host)
		},
	}

	// Wildcard certs for the space base domain(s) (wildcard.go): any host one
	// label under a configured domain is served the wildcard; everything else —
	// and those hosts too, until the first wildcard issuance lands — takes the
	// per-host autocert path above. Note the deliberate side effect: an unknown
	// *.11ch.at host now completes the handshake and gets the fallback/404
	// instead of a TLS error, since no per-host cert has to be minted first.
	tlsCfg := m.TLSConfig()
	if doms := splitDomains(*wildcardDomains); len(doms) > 0 {
		if token := os.Getenv("LCHAT_DNSIMPLE_TOKEN"); token == "" {
			log.Printf("router: LCHAT_WILDCARD_DOMAINS set but LCHAT_DNSIMPLE_TOKEN missing — wildcard certs stay off (per-host issuance continues)")
		} else {
			wc := newWildcardManager(doms, *acmeCache, token)
			go wc.run()
			inner := tlsCfg.GetCertificate
			tlsCfg.GetCertificate = func(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
				if cert := wc.certFor(hello.ServerName); cert != nil {
					return cert, nil
				}
				return inner(hello)
			}
		}
	}

	// Reload routes on SIGHUP (add-instance/deploy will also trigger this via the
	// control socket in a later step).
	sighup := make(chan os.Signal, 1)
	signal.Notify(sighup, syscall.SIGHUP)
	go func() {
		for range sighup {
			if err := rt.reload(); err != nil {
				log.Printf("router: reload failed: %v", err)
				continue
			}
			log.Printf("router: reloaded (%d route(s))", len(rt.current()))
		}
	}()

	// The non-ACME :80 handler. Known hosts get autocert's classic redirect to
	// https (GET/HEAD only, 302 — mirrored here since supplying any fallback
	// replaces it); unknown hosts go to the fallback URL instead of a redirect
	// into a doomed TLS handshake (no cert will ever exist for them).
	httpFallback := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := r.Host
		if h, _, err := net.SplitHostPort(host); err == nil {
			host = h
		}
		if !rt.allowed(host) {
			rt.unknownHost(w, r)
			return
		}
		if r.Method != "GET" && r.Method != "HEAD" {
			http.Error(w, "Use HTTPS", http.StatusBadRequest)
			return
		}
		http.Redirect(w, r, "https://"+host+r.URL.RequestURI(), http.StatusFound)
	})

	// ReadHeaderTimeout guards the public front door against Slowloris-style slow-
	// header connection exhaustion. No ReadTimeout/WriteTimeout — those would break
	// long-lived proxied WebSockets.
	httpSrv := &http.Server{Addr: *httpAddr, Handler: m.HTTPHandler(httpFallback), ReadHeaderTimeout: 10 * time.Second}
	httpsSrv := &http.Server{Addr: *httpsAddr, Handler: rt, TLSConfig: tlsCfg, ReadHeaderTimeout: 10 * time.Second}

	// :80 serves the ACME HTTP-01 challenge and redirects everything else to https.
	go func() {
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("router: http listener %s: %v", *httpAddr, err)
		}
	}()
	go func() {
		log.Printf("router: serving %d route(s) on %s (registry %s, acme cache %s)",
			len(rt.current()), *httpsAddr, *registryPath, *acmeCache)
		if err := httpsSrv.ListenAndServeTLS("", ""); err != nil && err != http.ErrServerClosed {
			log.Fatalf("router: https listener %s: %v", *httpsAddr, err)
		}
	}()

	// Graceful shutdown on SIGTERM/SIGINT (e.g. a router binary upgrade): stop
	// accepting and drain in-flight HTTP before exiting. Proxied WebSockets are
	// hijacked (not drained); they reconnect through the new router.
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	<-stop
	log.Printf("router: draining and shutting down")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = httpsSrv.Shutdown(ctx)
	_ = httpSrv.Shutdown(ctx)
}
