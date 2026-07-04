package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/crypto/acme/autocert"
)

// router is the multi-instance front door: it terminates TLS (autocert) and
// reverse-proxies each configured host to its backend's unix socket. The
// host→backend map is swapped atomically, so reloads and zero-downtime deploys
// never drop a live connection. See docs/instance-router.md.
type router struct {
	reg       *Registry
	upstreams atomic.Pointer[map[string]*httputil.ReverseProxy]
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
	m := make(map[string]*httputil.ReverseProxy, len(routes))
	for _, t := range routes {
		// Only serve ready routes: a 'creating'/'failed' entry has no working
		// backend, so proxying it (and minting a cert for it) would just stall → 502.
		if t.Socket == "" || t.Status != "ready" {
			continue
		}
		m[t.Host] = unixProxy(t.Socket)
	}
	rt.upstreams.Store(&m)
	return nil
}

func (rt *router) current() map[string]*httputil.ReverseProxy {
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
	proxy, ok := rt.current()[host]
	if !ok {
		http.Error(w, "unknown host", http.StatusNotFound)
		return
	}
	proxy.ServeHTTP(w, r)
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
	_ = fs.Parse(args)

	reg, err := openRegistry(*registryPath)
	if err != nil {
		log.Fatalf("router: open registry %s: %v", *registryPath, err)
	}
	rt, err := newRouter(reg)
	if err != nil {
		log.Fatalf("router: load routes: %v", err)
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

	// ReadHeaderTimeout guards the public front door against Slowloris-style slow-
	// header connection exhaustion. No ReadTimeout/WriteTimeout — those would break
	// long-lived proxied WebSockets.
	httpSrv := &http.Server{Addr: *httpAddr, Handler: m.HTTPHandler(nil), ReadHeaderTimeout: 10 * time.Second}
	httpsSrv := &http.Server{Addr: *httpsAddr, Handler: rt, TLSConfig: m.TLSConfig(), ReadHeaderTimeout: 10 * time.Second}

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
