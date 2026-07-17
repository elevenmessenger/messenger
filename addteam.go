package main

// 🤖 `jelly add-team` — the provisioning half of the per-team mesh, following
// Eleven's add-instance conventions: /data/<host>.db is the team's world,
// /data/<host>.env holds its env contract (the one plaintext copy of the
// admin token — the instance itself stores only the hash), and a registry row
// tells the router where the unix socket lives. Deploys never touch /data;
// removal deliberately leaves it behind.

import (
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

var validHostRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$`)

func runAddTeam(args []string) {
	fset := flag.NewFlagSet("add-team", flag.ExitOnError)
	name := fset.String("name", "", "team display name (default: derived from host)")
	supportPub := fset.String("support-pub", os.Getenv("JELLY_SUPPORT_PUB"), "vendor support public key (enables share-with-support)")
	dataDir := fset.String("data-dir", envOr("JELLY_DATA_DIR", "/data"), "per-team data directory")
	socketDir := fset.String("socket-dir", envOr("JELLY_SOCKET_DIR", "/run/jelly"), "unix socket directory")
	registry := fset.String("registry", envOr("JELLY_REGISTRY", "/data/registry.db"), "router registry database")
	fset.Parse(args)
	if fset.NArg() != 1 {
		log.Fatal("usage: jelly add-team [flags] <host>   e.g. jelly add-team acme-tools.letsjelly.com")
	}
	host := strings.ToLower(fset.Arg(0))
	if !validHostRe.MatchString(host) {
		log.Fatalf("%q is not a valid hostname (it becomes a filename and a socket path)", host)
	}
	if *name == "" {
		*name = strings.Split(host, ".")[0]
	}

	dbPath := filepath.Join(*dataDir, host+".db")
	envPath := filepath.Join(*dataDir, host+".env")
	socket := filepath.Join(*socketDir, host+".sock")
	if _, err := os.Stat(envPath); err == nil {
		log.Fatalf("%s already exists — re-running add-team would mint fresh tokens and invalidate saved links", envPath)
	}

	adminTok := randomToken()
	setupTok := randomToken()
	inboundTok := randomToken()

	db, err := openDB(dbPath)
	if err != nil {
		log.Fatalf("create db: %v", err)
	}
	s := &Server{db: db}
	s.setConfig("team_name", *name)
	s.setConfig("host", host)
	s.setConfig("setup_token_hash", hashToken(setupTok))
	s.setConfig("inbound_token_hash", hashToken(inboundTok))
	if *supportPub != "" {
		s.setConfig("support_pub", *supportPub)
	}
	if _, err := db.Exec(`INSERT INTO mailboxes(name,slug,is_default) VALUES('Inbox','inbox',1)`); err != nil {
		log.Fatalf("seed mailbox: %v", err)
	}
	db.Close()

	if err := writeEnvFile(envPath, map[string]string{
		"JELLY_ADMIN_TOKEN": adminTok,
		"JELLY_DB":          dbPath,
		"JELLY_SOCKET":      socket,
		"JELLY_HOST":        host,
	}); err != nil {
		log.Fatalf("write env: %v", err)
	}

	reg, err := openRegistry(*registry)
	if err != nil {
		log.Fatalf("registry: %v", err)
	}
	_, err = reg.Exec(`INSERT INTO routes(host,socket,status,created_at) VALUES(?,?,'ready',?)
		ON CONFLICT(host) DO UPDATE SET socket=excluded.socket, status='ready'`, host, socket, now())
	reg.Close()
	if err != nil {
		log.Fatalf("registry: %v", err)
	}

	fmt.Printf(`team %s provisioned

  data:      %s
  env:       %s (0600 — the only plaintext copy of the admin token)
  socket:    %s (start with: env $(cat %s | xargs) ./jelly)

owner setup (browser generates the team keypair; the server keeps only the public half):
  https://%s/setup#%s

Postmark inbound webhook for this team's server stream:
  https://%s/api/inbound/postmark?token=%s

systemd: enable jelly@%s (see deploy/systemd/), then the router picks the socket up within 2s.
`, host, dbPath, envPath, socket, envPath, host, setupTok, host, inboundTok, host)
}

func writeEnvFile(path string, vars map[string]string) error {
	keys := make([]string, 0, len(vars))
	for k := range vars {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		fmt.Fprintf(&b, "%s=%s\n", k, vars[k])
	}
	return os.WriteFile(path, []byte(b.String()), 0o600)
}
