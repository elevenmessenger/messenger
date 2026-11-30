// 🤖 eleven-status: the public status site, status.elevenmessenger.com.
//
// One small Go binary on Carloku's SHARED fleet, deliberately not on fleet
// `eleven` (kepler): a status page must not go dark with the box it reports
// on. It is the same shape as push and home: Carloku starts it as
// `status --socket <path> --db <path>`, it answers GET /healthz with
// "ok <build>", and everything it knows lives in its one SQLite file.
//
// Nothing runs on a timer inside the process. `carlos schedule` POSTs:
//
//	/jobs/poll  every 5 minutes: check every service (probes.go)
//	/jobs/slow  every hour: the :22 probe, Amadan's ledger, the archive
//	            import until it is complete, the daily integrity check
//
// with the instance's CARLOS_ADMIN_TOKEN as the bearer. A visitor who POSTs
// gets a 401 and costs nothing. `ops carloku status` declares the schedules.
//
// What it publishes, and the rules it keeps: docs/status.md § The status app.
package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	statusweb "lchat/web/status"
)

type config struct {
	archiveURL     string
	amadanURL      string
	amadanRepo     string
	amadanToken    string
	amadanBranches []string
	boxes          string
	handles        map[string]string // lower-cased author address → public handle
	runVcpus       string
	runGrid        string
	runSpaces      string
}

type Server struct {
	db            *DB
	cfg           config
	services      []service
	client        *http.Client
	archiveClient *http.Client
	web           fs.FS // the committed web/status files
	notes         noteSet
	now           func() time.Time
	jobsToken     [32]byte
	jobs          map[string]*sync.Mutex
	pages         *pages
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func loadConfig() config {
	c := config{
		archiveURL:  envOr("LCHAT_STATUS_ARCHIVE_URL", "https://eleven-status-427880590669.s3.eu-west-1.amazonaws.com"),
		amadanURL:   envOr("LCHAT_STATUS_AMADAN_URL", "https://amadan.net"),
		amadanRepo:  envOr("LCHAT_STATUS_AMADAN_REPO", "elevenmessenger/messenger"),
		amadanToken: os.Getenv("AMADAN_TOKEN"),
		boxes:       os.Getenv("LCHAT_STATUS_BOXES"),
		handles:     map[string]string{},
		runVcpus:    os.Getenv("LCHAT_STATUS_RUN_VCPUS"),
		runGrid:     os.Getenv("LCHAT_STATUS_RUN_GRID"),
		runSpaces:   os.Getenv("LCHAT_STATUS_RUN_SPACES"),
	}
	for _, b := range strings.Split(envOr("LCHAT_STATUS_AMADAN_BRANCHES", "main"), ",") {
		if b = strings.TrimSpace(b); b != "" {
			c.amadanBranches = append(c.amadanBranches, b)
		}
	}
	// LCHAT_STATUS_HANDLES: "address=Handle,address=Handle". Sealed, because
	// the addresses are exactly what must never reach the page.
	for _, p := range strings.Split(os.Getenv("LCHAT_STATUS_HANDLES"), ",") {
		if a, h, ok := strings.Cut(strings.TrimSpace(p), "="); ok && a != "" && h != "" {
			c.handles[strings.ToLower(a)] = h
		}
	}
	return c
}

func newServer(db *DB, cfg config) *Server {
	s := &Server{
		db: db, cfg: cfg, services: defaultServices,
		client:        &http.Client{Timeout: 30 * time.Second},
		archiveClient: &http.Client{Timeout: 5 * time.Minute},
		web:           statusweb.FS,
		now:           time.Now,
		jobs:          map[string]*sync.Mutex{"poll": {}, "slow": {}},
	}
	s.notes = loadNotes(s.web)
	s.pages = mustPages()
	return s
}

func main() {
	addr := flag.String("addr", envOr("ADDR", ":1751"), "listen address (env: ADDR)")
	socket := flag.String("socket", "", "unix socket to serve on (Carloku's launch flag); overrides -addr")
	dbPath := flag.String("db", envOr("LCHAT_STATUS_DB", "status.db"), "SQLite path (env: LCHAT_STATUS_DB)")
	once := flag.String("run", "", "run one job (poll|slow|import) against -db and exit; for local use")
	flag.Parse()
	if *socket != "" {
		*addr = *socket
	}
	db, err := openDB(*dbPath)
	if err != nil {
		log.Fatalf("status: open db: %v", err)
	}
	s := newServer(db, loadConfig())
	s.rebuildAll()
	if *once != "" {
		if err := s.runJob(context.Background(), *once); err != nil {
			log.Fatalf("status: %s: %v", *once, err)
		}
		return
	}
	tok := os.Getenv("CARLOS_ADMIN_TOKEN")
	if tok == "" {
		tok = os.Getenv("LCHAT_STATUS_JOBS_TOKEN") // a hand-run server, not Carloku
	}
	if tok != "" {
		s.jobsToken = sha256.Sum256([]byte(tok))
		log.Printf("status: scheduled jobs on (POST /jobs/poll|slow, platform token)")
	}
	log.Printf("status: listening on %s (db %s, %d services, amadan %t, boxes %d)",
		*addr, *dbPath, len(s.services), s.cfg.amadanToken != "", len(parseBoxes(s.cfg.boxes)))
	if err := serve(*addr, s.handler()); err != nil {
		log.Fatal(err)
	}
}

// serve: a path-like addr is a unix socket (Carloku, or a router box), else TCP.
func serve(addr string, h http.Handler) error {
	srv := &http.Server{Handler: h, ReadHeaderTimeout: 10 * time.Second}
	if !strings.HasPrefix(addr, "/") {
		srv.Addr = addr
		return srv.ListenAndServe()
	}
	if c, err := net.DialTimeout("unix", addr, 200*time.Millisecond); err == nil {
		c.Close()
		return fmt.Errorf("socket %s is already in use by another process", addr)
	}
	if err := os.Remove(addr); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove stale socket %s: %w", addr, err)
	}
	ln, err := net.Listen("unix", addr)
	if err != nil {
		return err
	}
	defer ln.Close()
	if err := os.Chmod(addr, 0o600); err != nil {
		return err
	}
	return srv.Serve(ln)
}

// ---- jobs ---------------------------------------------------------------------------

func (s *Server) runJob(ctx context.Context, name string) error {
	switch name {
	case "poll":
		return s.runProbes(ctx)
	case "slow":
		return s.slowJob(ctx)
	case "import":
		rep := s.importArchive(ctx)
		s.rebuildAll()
		log.Printf("status: import: %d fetched, %d already held, %d failed, complete %t", rep.Fetched, rep.Skipped, rep.Failed, rep.Complete)
		return nil
	}
	return fmt.Errorf("no such job %q", name)
}

// slowJob is the hourly tick. Each part is independent: one failing (Amadan
// unreachable, say) never stops the others.
func (s *Server) slowJob(ctx context.Context) error {
	s.runHardening(ctx)
	if err := s.pollAmadan(ctx); err != nil {
		log.Printf("status: amadan: %v", err)
	}
	if s.db.get("import.complete") != "true" || s.now().Sub(s.db.getTime("import.last")) > 6*time.Hour {
		ictx, cancel := context.WithTimeout(ctx, 20*time.Minute)
		rep := s.importArchive(ictx)
		cancel()
		log.Printf("status: import: %d fetched, %d already held, %d failed, complete %t", rep.Fetched, rep.Skipped, rep.Failed, rep.Complete)
	}
	s.rebuildAll()
	if s.now().Sub(s.db.getTime("integrity.at")) > 23*time.Hour {
		files, bad, missing := s.checkIntegrity()
		log.Printf("status: integrity: %d files, %d changed, %d missing", files, bad, missing)
	}
	s.pruneProbes()
	return nil
}

func bearer(r *http.Request) string {
	h := r.Header.Get("Authorization")
	if len(h) > 7 && strings.EqualFold(h[:7], "bearer ") {
		return strings.TrimSpace(h[7:])
	}
	return ""
}

func (s *Server) jobsHandler(w http.ResponseWriter, r *http.Request) {
	got := sha256.Sum256([]byte(bearer(r)))
	if s.jobsToken == ([32]byte{}) || subtle.ConstantTimeCompare(got[:], s.jobsToken[:]) != 1 {
		http.Error(w, "bad or missing platform token", http.StatusUnauthorized)
		return
	}
	name := r.PathValue("name")
	mu, ok := s.jobs[name]
	if !ok {
		http.Error(w, "no such job", http.StatusNotFound)
		return
	}
	// One run at a time per job: a tick that lands while the last one is
	// still going is answered, not queued.
	if !mu.TryLock() {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "detail": "already running"})
		return
	}
	defer mu.Unlock()
	start := time.Now()
	if err := s.runJob(r.Context(), name); err != nil {
		log.Printf("status: job %s: %v", name, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "ms": time.Since(start).Milliseconds()})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
