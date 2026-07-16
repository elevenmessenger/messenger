package main

// 🤖 The subdomain router — a compact port of Eleven's router.go: one process
// per team, each serving a unix socket under the socket dir; the router
// reverse-proxies by Host header from an atomically-swapped map rebuilt off a
// registry SQLite database (routing config only — never team data). What this
// port deliberately leaves in Eleven, carried over unchanged when this leaves
// prototype: TLS termination (autocert + the DNS-01 wildcard manager in
// wildcard.go, so *.letsjelly.com needs no per-team issuance), the systemd
// hardening, hibernation (activator.go), and the multi-box mesh (mesh.go).
// docs/instance-router.md documents that machinery; none of it depends on the
// app behind the socket.

import (
	"context"
	"database/sql"
	"flag"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

func openRegistry(path string) (*sql.DB, error) {
	db, err := openDBBare(path)
	if err != nil {
		return nil, err
	}
	_, err = db.Exec(`CREATE TABLE IF NOT EXISTS routes (
		host TEXT PRIMARY KEY,
		socket TEXT NOT NULL,
		status TEXT NOT NULL DEFAULT 'ready',
		created_at INTEGER NOT NULL
	)`)
	if err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

// openDBBare opens a SQLite file without the app schema (the registry has its
// own single table).
func openDBBare(path string) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file:"+path+"?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	return db, nil
}

type teamRouter struct {
	registryPath string
	routes       atomic.Pointer[map[string]*httputil.ReverseProxy]
}

func (rt *teamRouter) reload() {
	reg, err := openRegistry(rt.registryPath)
	if err != nil {
		log.Printf("router: registry open: %v", err)
		return
	}
	defer reg.Close()
	rows, err := reg.Query(`SELECT host, socket FROM routes WHERE status='ready'`)
	if err != nil {
		log.Printf("router: registry read: %v", err)
		return
	}
	defer rows.Close()
	m := map[string]*httputil.ReverseProxy{}
	for rows.Next() {
		var host, socket string
		rows.Scan(&host, &socket)
		m[strings.ToLower(host)] = unixProxy(socket)
	}
	rt.routes.Store(&m)
}

// unixProxy proxies to an instance's unix socket, preserving the client Host.
// The short dial retry masks the socket-absent gap during instance restarts
// (Eleven's dialUnixWithRetry, trimmed).
func unixProxy(socket string) *httputil.ReverseProxy {
	p := httputil.NewSingleHostReverseProxy(&url.URL{Scheme: "http", Host: "unix"})
	p.Transport = &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var lastErr error
			deadline := time.Now().Add(5 * time.Second)
			for {
				c, err := net.Dial("unix", socket)
				if err == nil {
					return c, nil
				}
				lastErr = err
				if time.Now().After(deadline) {
					return nil, lastErr
				}
				time.Sleep(250 * time.Millisecond)
			}
		},
	}
	return p
}

func (rt *teamRouter) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	host := strings.ToLower(r.Host)
	if h, _, err := net.SplitHostPort(r.Host); err == nil {
		host = strings.ToLower(h)
	}
	m := rt.routes.Load()
	if m != nil {
		if p, ok := (*m)[host]; ok {
			p.ServeHTTP(w, r)
			return
		}
	}
	http.Error(w, "no such team", http.StatusNotFound)
}

func runRouter(args []string) {
	fset := flag.NewFlagSet("router", flag.ExitOnError)
	registry := fset.String("registry", envOr("JELLY_REGISTRY", "/data/registry.db"), "registry database")
	addr := fset.String("addr", envOr("JELLY_HTTP_ADDR", ":8080"), "listen address")
	fset.Parse(args)

	rt := &teamRouter{registryPath: *registry}
	rt.reload()

	// 2s registry poll + SIGHUP, like Eleven (a fresh connection per poll
	// dodges the cross-process WAL visibility quirk).
	hup := make(chan os.Signal, 1)
	signal.Notify(hup, syscall.SIGHUP)
	go func() {
		tick := time.NewTicker(2 * time.Second)
		for {
			select {
			case <-tick.C:
			case <-hup:
			}
			rt.reload()
		}
	}()

	log.Printf("jelly router on %s (registry %s)", *addr, *registry)
	log.Fatal(http.ListenAndServe(*addr, rt))
}
