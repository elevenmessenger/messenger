package main

// The control daemon: the box's localhost-only provisioning surface, anticipated
// in docs/instance-router.md as "the god surface … never exposed on a served
// hostname". It executes the same creation core as `lchat add-instance`
// (addInstance in control.go) on behalf of the unprivileged cloud provisioner
// service (cloud.go), which is the public, policy-enforcing face at
// cloud.elevenmessenger.com. The split exists because creation needs root
// (systemctl, /opt/lchat writes) while everything network-facing runs sandboxed
// as the lchat user. See docs/cloud-provisioner.md.
//
// Auth: every unit on the box shares the lchat uid, so socket permissions can't
// distinguish the cloud service from a compromised instance. The gate is a
// bearer token in a root-only file (/etc/lchat/control.token, 0600) that the
// cloud unit alone receives via systemd LoadCredential.

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/user"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// controlTokenPath is root-owned (0600): readable by controld and loadable into
// the cloud unit by systemd, but never by anything running as the lchat user.
const controlTokenPath = "/etc/lchat/control.token"

// freeDiskBytes reports the free space where instance DBs live. A var so tests
// can simulate a full disk without filling one.
var freeDiskBytes = func(path string) (uint64, error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(path, &st); err != nil {
		return 0, err
	}
	return uint64(st.Bavail) * uint64(st.Bsize), nil
}

// controld is the daemon's state: the registry it counts and creates into, the
// capacity policy, and the token gate. Creation is serialized (mu) so the
// capacity check and the create it guards are atomic.
type controld struct {
	reg          *Registry
	tokenHash    string
	maxInstances int
	minFreeGB    int
	mu           sync.Mutex
}

// controlCreateReq mirrors addInstanceOpts across the socket. AdminToken is the
// migration path (import an existing token) — unused by the cloud provisioner,
// kept so the control API can do everything the CLI can.
type controlCreateReq struct {
	Host           string `json:"host"`
	AdminToken     string `json:"admin_token,omitempty"`
	AppStoreURL    string `json:"app_store_url,omitempty"`
	HomeOrigin     string `json:"home_origin,omitempty"`
	PushRelayURL   string `json:"push_relay_url,omitempty"`
	PushRelayToken string `json:"push_relay_token,omitempty"`
}

// controlErr is the wire error shape: a stable machine code plus a human
// message, so callers never parse message strings.
type controlErr struct {
	Code    string `json:"error"`
	Message string `json:"message"`
}

func writeControlErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, controlErr{Code: code, Message: msg})
}

func (c *controld) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /instances", c.auth(c.createHandler))
	mux.HandleFunc("DELETE /instances/{host}", c.auth(c.deleteHandler))
	mux.HandleFunc("GET /instances/{host}/stats", c.auth(c.statsHandler))
	return mux
}

// statsHandler reports the reaper's guards for a space — setup_complete, member
// count, and has_content (any message or thread). Read-only against the live
// instance DB. validHost guards the DB path against traversal before it's joined
// with the data dir.
func (c *controld) statsHandler(w http.ResponseWriter, r *http.Request) {
	host := strings.ToLower(strings.TrimSpace(r.PathValue("host")))
	if !validHost(host) {
		writeControlErr(w, http.StatusBadRequest, "invalid_host", "not a valid hostname")
		return
	}
	members, setupComplete, hasContent, err := instanceStatus(host)
	if err != nil {
		if os.IsNotExist(err) {
			writeControlErr(w, http.StatusNotFound, "unknown_host", "no such instance")
			return
		}
		log.Printf("controld: stats %s: %v", host, err)
		writeControlErr(w, http.StatusInternalServerError, "stats_failed", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"host": host, "members": members, "setup_complete": setupComplete, "has_content": hasContent})
}

// deleteHandler deprovisions one instance (self-serve space deletion, reached
// via the cloud provisioner which enforces ownership). The instance's data is
// archived to /data/trash, not destroyed — see deleteInstance.
func (c *controld) deleteHandler(w http.ResponseWriter, r *http.Request) {
	host := r.PathValue("host")
	c.mu.Lock()
	defer c.mu.Unlock()
	err := deleteInstance(c.reg, host)
	switch {
	case errors.Is(err, errInvalidHost):
		writeControlErr(w, http.StatusBadRequest, "invalid_host", err.Error())
		return
	case errors.Is(err, errUnknownHost):
		writeControlErr(w, http.StatusNotFound, "unknown_host", err.Error())
		return
	case err != nil:
		log.Printf("controld: delete %s: %v", host, err)
		writeControlErr(w, http.StatusInternalServerError, "delete_failed", err.Error())
		return
	}
	log.Printf("controld: deleted %s (data archived to trash)", host)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// auth gates a handler behind the control token (constant-time hash compare,
// same pattern as the push relay's admin gate).
func (c *controld) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !tokenHashEqual(bearerTokenHeader(r), c.tokenHash) {
			writeControlErr(w, http.StatusUnauthorized, "unauthorized", "bad or missing control token")
			return
		}
		next(w, r)
	}
}

// atCapacity applies the box capacity policy: an instance-count ceiling and a
// free-disk floor (disk, not RAM, is the binding resource — see
// docs/instance-router.md § Sizing). It returns a human reason when full.
func (c *controld) atCapacity() (string, error) {
	routes, err := c.reg.list()
	if err != nil {
		return "", err
	}
	n := 0
	for _, r := range routes {
		if r.Kind == "instance" {
			n++
		}
	}
	if n >= c.maxInstances {
		return fmt.Sprintf("instance limit reached (%d/%d)", n, c.maxInstances), nil
	}
	free, err := freeDiskBytes(instanceDataDir)
	if err != nil {
		return "", err
	}
	if free < uint64(c.minFreeGB)<<30 {
		return fmt.Sprintf("low disk (%.1f GB free, floor %d GB)", float64(free)/(1<<30), c.minFreeGB), nil
	}
	return "", nil
}

func (c *controld) createHandler(w http.ResponseWriter, r *http.Request) {
	var req controlCreateReq
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		writeControlErr(w, http.StatusBadRequest, "bad_request", "invalid JSON body")
		return
	}

	// One create at a time: the capacity check and the creation it authorizes
	// must not interleave with another create.
	c.mu.Lock()
	defer c.mu.Unlock()

	reason, err := c.atCapacity()
	if err != nil {
		writeControlErr(w, http.StatusInternalServerError, "create_failed", err.Error())
		return
	}
	if reason != "" {
		log.Printf("controld: refusing %s: %s", req.Host, reason)
		writeControlErr(w, http.StatusServiceUnavailable, "at_capacity", reason)
		return
	}

	res, err := addInstance(c.reg, addInstanceOpts{
		Host:           req.Host,
		AdminToken:     req.AdminToken,
		AppStoreURL:    req.AppStoreURL,
		HomeOrigin:     req.HomeOrigin,
		PushRelayURL:   req.PushRelayURL,
		PushRelayToken: req.PushRelayToken,
		// Provisioner-created spaces stay systemd-managed (Hibernate=false) for
		// now; hibernate-by-default cloud spaces are a later, deliberate flip.
		Hibernate: false,
	})
	switch {
	case errors.Is(err, errInvalidHost):
		writeControlErr(w, http.StatusBadRequest, "invalid_host", err.Error())
		return
	case errors.Is(err, errHostExists):
		writeControlErr(w, http.StatusConflict, "host_exists", err.Error())
		return
	case err != nil:
		log.Printf("controld: create %s: %v", req.Host, err)
		writeControlErr(w, http.StatusInternalServerError, "create_failed", err.Error())
		return
	}
	log.Printf("controld: created %s", res.Host)
	writeJSON(w, http.StatusCreated, map[string]any{
		"host":       res.Host,
		"url":        "https://" + res.Host,
		"setup_link": res.SetupLink, // "" if the mint failed; admin_link still bootstraps
		"admin_link": "https://" + res.Host + "/admin#token=" + res.AdminToken,
	})
}

// tokenHashEqual compares a presented token against a stored hash in constant
// time (cf. the push relay's admin gate).
func tokenHashEqual(token, wantHash string) bool {
	return token != "" && subtle.ConstantTimeCompare([]byte(hashToken(token)), []byte(wantHash)) == 1
}

// bearerTokenHeader pulls the token out of "Authorization: Bearer <t>".
func bearerTokenHeader(r *http.Request) string {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if len(h) > len(p) && h[:len(p)] == p {
		return h[len(p):]
	}
	return ""
}

// runControld: `lchat controld` — serve the control API on a local unix socket.
// Runs as root (the lchat-control.service unit): it's the one process allowed to
// call systemctl and write the version store, and it is never routed publicly.
func runControld(args []string) {
	fs := flag.NewFlagSet("controld", flag.ExitOnError)
	registryPath := fs.String("registry", envOr("LCHAT_REGISTRY", "/data/registry.db"), "router registry SQLite path")
	socketPath := fs.String("socket", envOr("LCHAT_CONTROL_SOCKET", "/run/lchat/control.sock"), "unix socket to serve the control API on")
	tokenFile := fs.String("token-file", envOr("LCHAT_CONTROL_TOKEN_FILE", controlTokenPath), "file holding the control bearer token")
	maxInstances := fs.Int("max-instances", envInt("LCHAT_MAX_INSTANCES", 40), "refuse creation beyond this many instances on the box")
	minFreeGB := fs.Int("min-free-gb", envInt("LCHAT_MIN_FREE_GB", 5), "refuse creation when the data disk has less than this free (GB)")
	trashKeepDays := fs.Int("trash-keep-days", envInt("LCHAT_TRASH_KEEP_DAYS", 0), "purge archived (deleted) spaces from /data/trash after this many days; 0 keeps them forever")
	_ = fs.Parse(args)

	tok, err := os.ReadFile(*tokenFile)
	if err != nil {
		die("controld: read token file: %v (run `lchat bootstrap` to mint it)", err)
	}
	reg, err := openRegistry(*registryPath)
	if err != nil {
		die("controld: open registry: %v", err)
	}
	c := &controld{
		reg:          reg,
		tokenHash:    hashToken(string(trimNL(tok))),
		maxInstances: *maxInstances,
		minFreeGB:    *minFreeGB,
	}

	if err := os.Remove(*socketPath); err != nil && !os.IsNotExist(err) {
		die("controld: remove stale socket: %v", err)
	}
	ln, err := net.Listen("unix", *socketPath)
	if err != nil {
		die("controld: listen %s: %v", *socketPath, err)
	}
	// 0660 + group lchat: the sandboxed services can connect (auth is the token,
	// not the socket), nobody else on the box can even dial.
	if err := os.Chmod(*socketPath, 0o660); err != nil {
		die("controld: chmod socket: %v", err)
	}
	if g, err := user.LookupGroup(serviceUser); err == nil {
		if gid, err := strconv.Atoi(g.Gid); err == nil {
			_ = os.Chown(*socketPath, -1, gid) // best-effort; needs root
		}
	}

	go runTrashPurge(time.Duration(*trashKeepDays) * 24 * time.Hour)

	log.Printf("controld: serving on %s (registry %s, max %d instances, %d GB disk floor)",
		*socketPath, *registryPath, *maxInstances, *minFreeGB)
	srv := &http.Server{Handler: c.handler(), ReadHeaderTimeout: 10 * time.Second}
	if err := srv.Serve(ln); err != nil {
		log.Fatal(err)
	}
}

// trimNL strips a single trailing newline a hand-edited token file may carry.
func trimNL(b []byte) []byte {
	for len(b) > 0 && (b[len(b)-1] == '\n' || b[len(b)-1] == '\r') {
		b = b[:len(b)-1]
	}
	return b
}

// envInt reads an integer env var, falling back on absent or malformed values.
func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}
