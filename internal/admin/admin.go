// 🤖 Package admin is `lchat admin`, the site Eleven's own operators use to
// see how the business is doing (docs/admin.md). It is a service of its own,
// not a page on home: home holds everyone's sign-ins, and a page that lists
// every team shouldn't share a process, a database or a session with them.
//
// What it can reach is the point of its design. It reads one thing, the
// cloud's report (internal/cloudreport: counts, plans and money), with a
// token that opens nothing else. It has no message, no key, no member's name,
// and no credential that could make or delete a space.
//
// Operators are the people named in LCHAT_ADMIN_OPERATORS. That list is
// checked on every request, so taking someone off it signs them out.
package admin

import (
	"crypto/ed25519"
	"embed"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"net/http"
	"net/mail"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"

	"lchat/internal/buildinfo"
	"lchat/internal/cli"
	"lchat/internal/envvar"
	"lchat/internal/listener"
	"lchat/internal/staticetag"
)

//go:embed web
var webFS embed.FS

type server struct {
	origin    string // https://admin.example.com, no trailing slash
	operators []operator
	linkKey   ed25519.PublicKey // checks operator links; the private half never comes here
	db        *store
	seal      *sealer
	wa        *webauthn.WebAuthn
	pages     *template.Template
	source    *source
	inviter   *inviter // nil = no invitations here
	now       func() time.Time
}

// operator is one person allowed in.
type operator struct{ Name, Email string }

// Initial is the letter in the sidebar's circle.
func (o operator) Initial() string {
	for _, r := range o.Name {
		return strings.ToUpper(string(r))
	}
	return ""
}

// FirstName is what an invitation is signed with.
func (o operator) FirstName() string {
	first, _, _ := strings.Cut(o.Name, " ")
	return first
}

// config is the service's settings, straight from the environment.
type config struct{ origin, operators, linkKey, cloudURL, cloudToken, homeURL, inviteKey, dbPath string }

func newServer(c config) (*server, error) {
	u, err := url.Parse(strings.TrimRight(c.origin, "/"))
	if err != nil || u.Host == "" || u.Path != "" || (u.Scheme != "https" && u.Hostname() != "localhost") {
		return nil, errors.New("LCHAT_ADMIN_ORIGIN must be this site's https address, like https://admin.example.com")
	}
	list, err := mail.ParseAddressList(c.operators)
	if err != nil {
		return nil, errors.New(`LCHAT_ADMIN_OPERATORS must be a list like "Sam Byrne <sam@example.com>, Jo Park <jo@example.com>"`)
	}
	s := &server{origin: u.Scheme + "://" + u.Host, now: time.Now}
	for _, a := range list {
		if a.Name == "" {
			return nil, errors.New("LCHAT_ADMIN_OPERATORS: every operator needs a name before their address")
		}
		s.operators = append(s.operators, operator{Name: a.Name, Email: strings.ToLower(a.Address)})
	}
	key, err := base64.StdEncoding.DecodeString(strings.TrimSpace(c.linkKey))
	if err != nil || len(key) != ed25519.PublicKeySize {
		return nil, errors.New("LCHAT_ADMIN_LINK_PUBLIC_KEY must be the public key from `lchat admin keygen`")
	}
	s.linkKey = key
	if s.wa, err = webauthn.New(&webauthn.Config{
		RPDisplayName: "Eleven admin", RPID: u.Hostname(), RPOrigins: []string{s.origin},
	}); err != nil {
		return nil, err
	}
	if s.pages, err = template.New("").Funcs(template.FuncMap{"num": num, "euro": euro}).ParseFS(webFS, "web/pages/*.html"); err != nil {
		return nil, err
	}
	if s.db, err = openStore(c.dbPath); err != nil {
		return nil, err
	}
	if s.inviter, err = newInviter(c.homeURL, c.inviteKey); err != nil {
		return nil, err
	}
	if s.source, err = newSource(c.cloudURL, c.cloudToken, s.db); err != nil {
		return nil, err
	}
	secret, err := s.db.secret()
	if err != nil {
		return nil, err
	}
	s.seal, err = newSealer(secret)
	return s, err
}

func (s *server) operator(email string) (operator, bool) {
	for _, o := range s.operators {
		if o.Email == email {
			return o, true
		}
	}
	return operator{}, false
}

func (s *server) handler() http.Handler {
	mux := http.NewServeMux()
	// Carloku's liveness probe: no token, no database.
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		fmt.Fprintf(w, "ok %s\n", buildinfo.Version)
	})
	static, _ := fs.Sub(webFS, "web/static")
	mux.Handle("GET /static/", staticetag.NoCache(http.StripPrefix("/static/", staticetag.Handler(static, http.FileServer(http.FS(static))))))

	mux.HandleFunc("GET /signin", s.signinPage)
	mux.HandleFunc("GET /join", s.joinPage)
	mux.HandleFunc("POST /api/signin/begin", s.signinBegin)
	mux.HandleFunc("POST /api/signin/finish", s.signinFinish)
	mux.HandleFunc("POST /api/join/begin", s.joinBegin)
	mux.HandleFunc("POST /api/join/finish", s.joinFinish)
	mux.HandleFunc("POST /signout", s.signout)

	mux.HandleFunc("GET /{$}", s.figures("overview", s.drawOverview))
	mux.HandleFunc("GET /overview", s.figures("overview", s.drawOverview))
	mux.HandleFunc("GET /teams", s.figures("teams", drawTeams))
	mux.HandleFunc("GET /teams/{host}", s.figures("teams", drawTeam))
	mux.HandleFunc("GET /business", s.figures("business", drawBusiness))
	if s.inviter != nil {
		mux.HandleFunc("GET /invitations", s.page(s.invitationsPage))
		mux.HandleFunc("GET /invitations/new", s.page(s.invitePage))
		mux.HandleFunc("POST /api/invitations", s.page(s.inviteSend))
	}

	// Refuses a POST another site's page sent (Sec-Fetch-Site and Origin), so
	// the session cookie alone is never enough to change something.
	return s.guard(http.NewCrossOriginProtection().Handler(mux))
}

// guard sets what every answer carries and caps every request body.
func (s *server) guard(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "same-origin")
		h.Set("X-Robots-Tag", "noindex, nofollow")
		h.Set("Cache-Control", "no-store") // the static handler sets its own
		if strings.HasPrefix(s.origin, "https:") {
			h.Set("Strict-Transport-Security", "max-age=31536000")
		}
		r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
		next.ServeHTTP(w, r)
	})
}

// RunCmd is `lchat admin <command>`.
func RunCmd(args []string) {
	cmd := ""
	if len(args) > 0 {
		cmd = args[0]
	}
	switch cmd {
	case "run":
		run(args[1:])
	case "keygen":
		runKeygen(args[1:])
	case "operator-link":
		runOperatorLink(args[1:])
	default:
		fmt.Fprintln(os.Stderr, `usage: lchat admin <command>

commands:
  run             serve the admin site
  keygen          make the key pair operator links are signed with
  operator-link   print a one-time link that lets an operator set up a device`)
		os.Exit(2)
	}
}

func run(args []string) {
	fset := flag.NewFlagSet("admin run", flag.ExitOnError)
	addr := fset.String("addr", envvar.Or("ADDR", ":1751"), "listen address (env: ADDR)")
	socket := fset.String("socket", envvar.Or("LCHAT_SOCKET", ""), "unix socket to serve on instead of -addr (env: LCHAT_SOCKET)")
	dbPath := fset.String("db", envvar.Or("LCHAT_ADMIN_DB", "admin.db"), "SQLite path (env: LCHAT_ADMIN_DB)")
	_ = fset.Parse(args)
	s, err := newServer(config{
		origin:     os.Getenv("LCHAT_ADMIN_ORIGIN"),
		operators:  os.Getenv("LCHAT_ADMIN_OPERATORS"),
		linkKey:    os.Getenv("LCHAT_ADMIN_LINK_PUBLIC_KEY"),
		cloudURL:   os.Getenv("LCHAT_ADMIN_CLOUD_URL"),
		cloudToken: os.Getenv("LCHAT_ADMIN_CLOUD_TOKEN"),
		homeURL:    os.Getenv("LCHAT_ADMIN_HOME_URL"),
		inviteKey:  os.Getenv("LCHAT_ADMIN_INVITE_KEY"),
		dbPath:     *dbPath,
	})
	if err != nil {
		cli.Die("admin: %v", err)
	}
	ln, desc, err := listener.Open(*addr, *socket)
	if err != nil {
		cli.Die("admin: %v", err)
	}
	log.Printf("admin: serving %s on %s for %d operator(s)", s.origin, desc, len(s.operators))
	srv := &http.Server{Handler: s.handler(), ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.Serve(ln))
}
