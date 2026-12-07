package main

// 🤖 Tests for eleven-status. They drive the real router through httptest,
// with the probes, the archive source and Amadan all pointed at local
// httptest servers; nothing here reaches the network.

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

var t0 = time.Date(2026, 11, 28, 14, 30, 0, 0, time.UTC)

func newTestStatus(t *testing.T) *Server {
	t.Helper()
	db, err := openDB(filepath.Join(t.TempDir(), "status.db"))
	if err != nil {
		t.Fatal(err)
	}
	s := newServer(db, config{amadanBranches: []string{"main"}, handles: map[string]string{}})
	now := t0
	s.now = func() time.Time { return now }
	s.jobsToken = sha256.Sum256([]byte("tick"))
	return s
}

func get(t *testing.T, s *Server, path string) (int, string) {
	t.Helper()
	rec := httptest.NewRecorder()
	s.handler().ServeHTTP(rec, httptest.NewRequest("GET", path, nil))
	return rec.Code, rec.Body.String()
}

func seedProbe(t *testing.T, s *Server, svc string, at time.Time, state string, ms int) {
	t.Helper()
	if _, err := s.db.sql.Exec(`INSERT INTO probes(service,ts,state,ms,build) VALUES(?,?,?,?,?)`, svc, at.Unix(), state, ms, "abc123"); err != nil {
		t.Fatal(err)
	}
}

// ---- probes and problems --------------------------------------------------------

func TestParseHealth(t *testing.T) {
	for _, c := range []struct {
		kind, body, build string
		ok                bool
	}{
		{"healthz", "ok 4354a305", "4354a305", true},
		{"healthz", "ok", "", true},
		{"healthz", "<html>edge error</html>", "", false},
		{"version", `{"build":"b9ca9e01","version":"x"}`, "b9ca9e01", true},
		{"version", `{"version":"x"}`, "", false},
	} {
		b, ok := parseHealth(c.kind, []byte(c.body))
		if b != c.build || ok != c.ok {
			t.Errorf("parseHealth(%s, %q) = %q,%v want %q,%v", c.kind, c.body, b, ok, c.build, c.ok)
		}
	}
}

func TestProbeStates(t *testing.T) {
	fast := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "ok v1") }))
	defer fast.Close()
	broken := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Error(w, "no", 502) }))
	defer broken.Close()
	impostor := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "hello") }))
	defer impostor.Close()
	c := fast.Client()
	ctx := context.Background()
	if r := probeOne(ctx, c, service{Slug: "a", URL: fast.URL, Kind: "healthz"}, t0); r.State != "ok" || r.Build != "v1" {
		t.Fatalf("fast: %+v", r)
	}
	if r := probeOne(ctx, c, service{Slug: "b", URL: broken.URL, Kind: "healthz"}, t0); r.State != "down" || r.Detail != "answered 502" {
		t.Fatalf("broken: %+v", r)
	}
	if r := probeOne(ctx, c, service{Slug: "c", URL: impostor.URL, Kind: "healthz"}, t0); r.State != "down" {
		t.Fatalf("impostor counted as up: %+v", r)
	}
	if r := probeOne(ctx, c, service{Slug: "d", URL: "http://127.0.0.1:1/", Kind: "healthz"}, t0); r.State != "down" {
		t.Fatalf("unreachable: %+v", r)
	}
}

func TestDeriveIncidents(t *testing.T) {
	mk := func(states ...string) []probeResult {
		var out []probeResult
		for i, s := range states {
			out = append(out, probeResult{TS: t0.Add(time.Duration(i) * 5 * time.Minute), State: s, Ms: 100 * (i + 1)})
		}
		return out
	}
	// A lone slow check is a blip, not a problem.
	if got := deriveIncidents("x", mk("ok", "slow", "ok", "ok")); len(got) != 0 {
		t.Fatalf("blip became %d incidents", len(got))
	}
	got := deriveIncidents("x", mk("ok", "slow", "slow", "down", "ok", "ok", "ok"))
	if len(got) != 1 {
		t.Fatalf("want 1 incident, got %d", len(got))
	}
	in := got[0]
	if in.Worst != "down" || in.Open() || !in.Started.Equal(t0.Add(5*time.Minute)) || !in.Ended.Equal(t0.Add(20*time.Minute)) {
		t.Fatalf("incident %+v", in)
	}
	if n := len(in.Timeline); n != 3 { // started slow, got worse, passed again
		t.Fatalf("timeline has %d items: %+v", n, in.Timeline)
	}
	// Still going: one pass after a problem is not an end.
	got = deriveIncidents("x", mk("slow", "slow", "ok"))
	if len(got) != 1 || !got[0].Open() {
		t.Fatalf("want one open incident: %+v", got)
	}
}

func TestOverviewStates(t *testing.T) {
	s := newTestStatus(t)
	code, body := get(t, s, "/")
	if code != 200 || !strings.Contains(body, "No checks have run yet.") {
		t.Fatalf("empty overview: %d", code)
	}
	for _, svc := range s.services {
		seedProbe(t, s, svc.Slug, t0.Add(-5*time.Minute), "ok", 120)
	}
	_, body = get(t, s, "/")
	if !strings.Contains(body, "Everything is working.") || !strings.Contains(body, "All 8 services passed their last check.") {
		t.Fatal("all-ok lead missing")
	}
	seedProbe(t, s, "fetch", t0.Add(-4*time.Minute), "slow", 6200)
	seedProbe(t, s, "fetch", t0.Add(-2*time.Minute), "slow", 7900)
	if err := s.rebuildIncidents(); err != nil {
		t.Fatal(err)
	}
	_, body = get(t, s, "/")
	for _, want := range []string{"Link previews are slow. Everything else is working.", "Slower than usual", "Link previews are slow", "Ongoing", "7.9 s"} {
		if !strings.Contains(body, want) {
			t.Errorf("problem overview lacks %q", want)
		}
	}
	code, body = get(t, s, "/service/fetch")
	if code != 200 || !strings.Contains(body, "Link previews are slow right now.") || !strings.Contains(body, "Updates on this problem") {
		t.Fatalf("service page: %d", code)
	}
	if code, _ := get(t, s, "/service/nope"); code != 404 {
		t.Fatalf("unknown service answered %d", code)
	}
}

func TestIncidentNoteAttaches(t *testing.T) {
	s := newTestStatus(t)
	s.notes = noteSet{{Service: "push", Started: t0.Add(-50 * time.Minute), Summary: "None were lost.",
		Updates: []noteUpdate{{At: t0.Add(-40 * time.Minute), Text: "Looking into it."}}}}
	seedProbe(t, s, "push", t0.Add(-60*time.Minute), "down", 10000)
	seedProbe(t, s, "push", t0.Add(-55*time.Minute), "down", 10000)
	seedProbe(t, s, "push", t0.Add(-50*time.Minute), "ok", 100)
	seedProbe(t, s, "push", t0.Add(-45*time.Minute), "ok", 100)
	if err := s.rebuildIncidents(); err != nil {
		t.Fatal(err)
	}
	ins := s.incidents("push", time.Time{})
	if len(ins) != 1 || ins[0].Note == nil || len(ins[0].Timeline) != 3 {
		t.Fatalf("note did not attach: %+v", ins)
	}
	_, body := get(t, s, "/")
	if !strings.Contains(body, "Notifications were down for 10 minutes") || !strings.Contains(body, "None were lost.") {
		t.Fatal("fixed incident or its note missing from the overview")
	}
}

func TestCalmLineSaysWhenChecksBegan(t *testing.T) {
	s := newTestStatus(t)
	seedProbe(t, s, "links", t0.Add(-time.Hour), "ok", 100)
	c := s.calm("links", 90, "")
	if len(c.Cells) != 90 || !strings.Contains(c.Summary, "Checks began on 28 November 2026") {
		t.Fatalf("calm: %d cells, %q", len(c.Cells), c.Summary)
	}
	if !strings.Contains(c.Cells[89].Class, "today") || !strings.Contains(c.Cells[0].Class, "old") {
		t.Fatal("today/old classes missing")
	}
}

// ---- jobs ------------------------------------------------------------------------

func TestJobsNeedThePlatformToken(t *testing.T) {
	s := newTestStatus(t)
	for _, auth := range []string{"", "Bearer wrong"} {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest("POST", "/jobs/poll", nil)
		if auth != "" {
			req.Header.Set("Authorization", auth)
		}
		s.handler().ServeHTTP(rec, req)
		if rec.Code != 401 {
			t.Fatalf("auth %q: %d", auth, rec.Code)
		}
	}
	ok := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "ok b1") }))
	defer ok.Close()
	s.services = []service{{Slug: "x", Name: "X", URL: ok.URL, Kind: "healthz"}}
	rec := httptest.NewRecorder()
	req := httptest.NewRequest("POST", "/jobs/poll", nil)
	req.Header.Set("Authorization", "Bearer tick")
	s.handler().ServeHTTP(rec, req)
	if rec.Code != 200 {
		t.Fatalf("poll with token: %d %s", rec.Code, rec.Body.String())
	}
	if p, ok := s.latest("x"); !ok || p.State != "ok" || p.Build != "b1" {
		t.Fatalf("probe not stored: %+v", p)
	}
}

// ---- archive import -----------------------------------------------------------------

func fakeBucket(t *testing.T, files map[string]string) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, ok := files[strings.TrimPrefix(r.URL.Path, "/")]
		if !ok {
			http.NotFound(w, r)
			return
		}
		io.WriteString(w, b)
	}))
}

func sha(s string) string { h := sha256.Sum256([]byte(s)); return "sha256:" + hex.EncodeToString(h[:]) }

func TestImportRebuildAndServe(t *testing.T) {
	transcript := `{"type":"user","message":{"role":"user","content":"Make the previews faster"},"origin":{"kind":"human"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"I will add a per-site deadline."},{"type":"tool_use","name":"Bash","input":{"command":"go test ./...\nmore"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}
{"type":"user","isMeta":true,"message":{"role":"user","content":"<command-name>/clear</command-name>"}}
`
	files := map[string]string{
		"prompts/contributors.json": `{"contributors":[{"slug":"paul-campbell","name":"Paul Campbell"}]}`,
		"prompts/paul-campbell/index.json": `{"sessions":[
			{"id":"s1","contributor":"Paul Campbell","models":["claude-opus-5"],"started_at":"2026-08-01T10:00:00Z","ended_at":"2026-08-01T11:00:00Z","prompts":1,"redactions":2,"first_prompt":"Make the previews faster","summary":"Give slow previews a shorter wait https://github.com/elevenmessenger/messenger/pull/1700"},
			{"id":"s2","contributor":"Paul Campbell","models":["claude-opus-5"],"started_at":"2026-08-02T10:00:00Z","ended_at":"2026-08-02T10:30:00Z","prompts":1,"withheld":"security"}]}`,
		"prompts/paul-campbell/prompts.json": `{"prompts":[{"c":"Paul Campbell","s":"s1","ts":"2026-08-01T10:00:00Z","n":1,"t":"Make the previews faster"}]}`,
		"prompts/paul-campbell/issues.json":  `{"https://github.com/elevenmessenger/messenger/pull/1700":{"title":"fetch: per-host deadline"}}`,
		"prompts/paul-campbell/s1.jsonl":     transcript,
		"ssh-sessions.json": `{"sessions":[
			{"id":"paul+fp+2026-11-20T10:00:00Z","operator":"Paul Campbell","start":"2026-11-20T10:00:00Z","end":"2026-11-20T10:38:00Z","connections":3,"source":"wireguard"},
			{"id":"paul+fp+2026-11-21T09:00:00Z","operator":"Paul Campbell","start":"2026-11-21T09:00:00Z","end":"2026-11-21T09:05:00Z","connections":1,"source":"public"}]}`,
		"ssh-entries.json": `[{"date":"2026-11-20","operator":"Paul Campbell","window":"09:50–10:40 UTC","why":"Moved the tunnel names across.","refs":["https://github.com/elevenmessenger/messenger/pull/1706"]},
			{"date":"2026-11-25","operator":"James Adam","window":"18:00–18:22 UTC","why":"(withheld: security)"}]`,
		"ledgers/old.json": `{"old":"ledger"}`,
	}
	files["prompts/paul-campbell/manifest.sha256.json"] = fmt.Sprintf(`{"files":{"s1.jsonl":%q}}`, sha(transcript))
	bucket := fakeBucket(t, files)
	defer bucket.Close()
	var keys []string
	for k := range files {
		keys = append(keys, k)
	}
	old := archiveKeysTxt
	archiveKeysTxt = strings.Join(keys, "\n") + "\nmissing/never.json\n"
	defer func() { archiveKeysTxt = old }()

	s := newTestStatus(t)
	s.cfg.archiveURL = bucket.URL
	s.archiveClient = bucket.Client()
	rep := s.importArchive(context.Background())
	if rep.Complete || rep.Failed != 1 || rep.Fetched != len(files) {
		t.Fatalf("import report %+v", rep)
	}
	s.rebuildAll()

	// Integrity: the stored transcript matches its published hash.
	if files, bad, missing := s.checkIntegrity(); files != 1 || bad != 0 || missing != 0 {
		t.Fatalf("integrity %d %d %d", files, bad, missing)
	}

	// Prompts: list, search, reader, withheld tombstone.
	_, body := get(t, s, "/prompts")
	for _, want := range []string{"2 AI sessions on the record. None changed after publishing.", "Give slow previews a shorter wait", "pull request 1700", "Withheld for security", "Record intact"} {
		if !strings.Contains(body, want) {
			t.Errorf("prompts page lacks %q", want)
		}
	}
	if _, body := get(t, s, "/prompts?q=previews+faster"); !strings.Contains(body, "Showing 1 session") {
		t.Error("prompt search did not narrow to one session")
	}
	_, body = get(t, s, "/prompts/s/s1")
	for _, want := range []string{"Prompt 1", "Make the previews faster", "Reply, 6 words", "Ran 1 command", "Bash: go test ./...", "Download the whole session"} {
		if !strings.Contains(body, want) {
			t.Errorf("session page lacks %q", want)
		}
	}
	if strings.Contains(body, "/clear") {
		t.Error("harness text shown as a prompt")
	}
	if _, body := get(t, s, "/prompts/s/s2"); !strings.Contains(body, "This session is withheld") {
		t.Error("withheld session shows text")
	}

	// Access: a joined session, a public one with no reason, a hand row.
	_, body = get(t, s, "/access")
	for _, want := range []string{"Shell session on the old router server, 38 minutes", "Moved the tunnel names across.", "Pull request 1706",
		"Admin tunnel", "Public internet", "No reason recorded", "Withheld for security", "Shell session, recorded by hand", "James Adam"} {
		if !strings.Contains(body, want) {
			t.Errorf("access page lacks %q", want)
		}
	}
	// A missing reason is noted quietly on its row, never as a headline chip.
	if strings.Contains(body, "has no reason") || strings.Contains(body, "chip warn big") {
		t.Error("missing reasons must not be headlined")
	}
	if _, body := get(t, s, "/access?missing=1"); !strings.Contains(body, "Showing 1 change") {
		t.Error("missing filter")
	}

	// The archive serves old paths, gzip as stored.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest("GET", "/ledgers/old.json", nil)
	req.Header.Set("Accept-Encoding", "gzip")
	s.handler().ServeHTTP(rec, req)
	if rec.Header().Get("Content-Encoding") != "gzip" {
		t.Fatalf("archive not gzip: %v", rec.Header())
	}
	zr, _ := gzip.NewReader(bytes.NewReader(rec.Body.Bytes()))
	if b, _ := io.ReadAll(zr); string(b) != `{"old":"ledger"}` {
		t.Fatalf("archived page: %q", b)
	}
	if _, body := get(t, s, "/prompts/paul-campbell/s1.jsonl"); body != transcript {
		t.Fatal("archived transcript not served whole")
	}
	if code, _ := get(t, s, "/nothing/here"); code != 404 {
		t.Fatalf("missing path answered %d", code)
	}

	// A second import fetches only what elevenbox still rewrites.
	rep = s.importArchive(context.Background())
	if rep.Fetched != 2 || rep.Skipped != len(files)-2 {
		t.Fatalf("re-import %+v", rep)
	}

	// Tamper with the stored copy: the next check must say so.
	if err := s.db.putArchive("prompts/paul-campbell/s1.jsonl", []byte("edited"), t0); err != nil {
		t.Fatal(err)
	}
	if _, bad, _ := s.checkIntegrity(); bad != 1 {
		t.Fatal("an edited transcript passed the integrity check")
	}
}

func TestEntryForMatchesTheOldPage(t *testing.T) {
	es := []whyEntry{
		{Date: "2026-11-20", Operator: "P", Window: "08:00–08:30 UTC", Why: "a"},
		{Date: "2026-11-20", Operator: "P", Window: "14:00–15:00 UTC", Why: "b"},
		{Date: "2026-11-20", Operator: "J", Window: "14:00–15:00 UTC", Why: "c"},
	}
	at := func(h, m int) time.Time { return time.Date(2026, 11, 20, h, m, 0, 0, time.UTC) }
	if i := entryFor(at(14, 10), at(14, 20), "P", es); i != 1 {
		t.Fatalf("overlap: %d", i)
	}
	if i := entryFor(at(9, 0), at(9, 0), "P", es); i != 0 {
		t.Fatalf("nearest: %d", i)
	}
	if i := entryFor(at(14, 10), at(14, 20), "X", es); i != -1 {
		t.Fatalf("other operator matched: %d", i)
	}
}

// ---- Amadan -----------------------------------------------------------------------

func TestAmadanReadAndFailClosed(t *testing.T) {
	var auth string
	hub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth = r.Header.Get("Authorization")
		if r.URL.Query().Get("before") != "" {
			json.NewEncoder(w).Encode(map[string]any{"entries": []any{}})
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"entries": []map[string]any{
			{"id": "e4", "type": "usage", "ts": "2026-11-27T10:05:00Z", "session": "a1", "model": "claude-opus-5", "tokens": map[string]int{"in": 1000, "cache_read": 50000, "cache_new": 2000, "out": 4000}},
			{"id": "e3", "type": "prompt", "ts": "2026-11-27T10:02:00Z", "session": "a2", "author": "paul@example.com", "origin": "human", "text": "use AKIAABCDEFGHIJKLMNOP for the bucket"},
			{"id": "e2", "type": "reply", "ts": "2026-11-27T10:01:00Z", "session": "a1", "origin": "llm", "text": "Done."},
			{"id": "e1", "type": "prompt", "ts": "2026-11-27T10:00:00Z", "session": "a1", "author": "paul@example.com", "origin": "human", "text": "Make the status page"},
		}})
	}))
	defer hub.Close()
	s := newTestStatus(t)
	s.cfg.amadanURL, s.cfg.amadanRepo, s.cfg.amadanToken = hub.URL, "eleven/messenger", "reader-token"
	s.cfg.handles["paul@example.com"] = "Paul Campbell"
	if err := s.pollAmadan(context.Background()); err != nil {
		t.Fatal(err)
	}
	if auth != "Bearer reader-token" {
		t.Fatalf("auth header %q", auth)
	}
	_, body := get(t, s, "/prompts")
	if !strings.Contains(body, "Make the status page") || !strings.Contains(body, "4,000") {
		t.Error("amadan session or its token count missing")
	}
	if strings.Contains(body, "AKIA") || strings.Contains(body, "paul@example.com") {
		t.Fatal("a secret or an address reached the page")
	}
	if !strings.Contains(body, "a check found something shaped like a secret") {
		t.Error("held session not explained")
	}
	// The counted half of the carbon tally starts with the usage entry.
	cv := s.carbon()
	if !cv.AmadanActive || cv.CountedTok < 4000 {
		t.Fatalf("carbon did not take the usage: %+v", cv.Spans)
	}
	// A second poll stops at the stored entries.
	if err := s.pollAmadan(context.Background()); err != nil {
		t.Fatal(err)
	}
	var n int
	s.db.sql.QueryRow(`SELECT COUNT(*) FROM amadan_entries`).Scan(&n)
	if n != 4 {
		t.Fatalf("%d entries after a second poll", n)
	}
}

// pktAdvert builds a smart-HTTP ref advertisement for refs.
func pktAdvert(refs ...string) string {
	pkt := func(s string) string { return fmt.Sprintf("%04x%s", len(s)+4, s) }
	out := pkt("# service=git-upload-pack\n") + "0000"
	for i, r := range refs {
		line := strings.Repeat(fmt.Sprint(i%10), 40) + " " + r
		if i == 0 {
			line += "\x00multi_ack side-band-64k"
		}
		out += pkt(line + "\n")
	}
	return out + "0000"
}

// Prompts land on feature-branch ledgers, so the reader lists every ledger
// ref and reads the ones that moved, not just main.
func TestAmadanReadsEveryLedgerBranch(t *testing.T) {
	var mu sync.Mutex
	advert := pktAdvert("refs/heads/main", "refs/amadan/ledger/main", "refs/amadan/ledger/pq-carry", "refs/amadan/ledger/pq-carry^{}")
	reads := map[string]int{}
	hub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		if strings.HasSuffix(r.URL.Path, "/info/refs") {
			if r.Header.Get("Authorization") != "" {
				t.Error("the reader token was sent to the git side")
			}
			io.WriteString(w, advert)
			return
		}
		br := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/api/v1/repos/eleven/messenger/branches/"), "/ledger")
		reads[br]++
		var entries []map[string]any
		if br == "pq-carry" && r.URL.Query().Get("before") == "" {
			entries = []map[string]any{{"id": "f1", "type": "prompt", "ts": "2026-12-03T10:00:00Z", "session": "b1", "author": "paul@example.com", "text": "Carry the PQ keys"}}
		}
		json.NewEncoder(w).Encode(map[string]any{"entries": entries})
	}))
	defer hub.Close()
	s := newTestStatus(t)
	s.cfg.amadanURL, s.cfg.amadanRepo, s.cfg.amadanToken = hub.URL, "eleven/messenger", "reader-token"
	s.cfg.handles["paul@example.com"] = "Paul Campbell"
	if err := s.pollAmadan(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, body := get(t, s, "/prompts"); !strings.Contains(body, "Carry the PQ keys") {
		t.Error("a feature-branch prompt did not reach the page")
	}
	if reads["main"] == 0 || reads["pq-carry"] == 0 || reads["pq-carry^{}"] != 0 {
		t.Fatalf("reads %v", reads)
	}
	// Unmoved refs are not read again; a moved one is.
	before := map[string]int{"main": reads["main"], "pq-carry": reads["pq-carry"]}
	if err := s.pollAmadan(context.Background()); err != nil {
		t.Fatal(err)
	}
	if reads["main"] != before["main"] || reads["pq-carry"] != before["pq-carry"] {
		t.Fatalf("unmoved refs read again: %v", reads)
	}
	mu.Lock()
	advert = strings.Replace(advert, strings.Repeat("2", 40), strings.Repeat("a", 40), 1)
	mu.Unlock()
	if err := s.pollAmadan(context.Background()); err != nil {
		t.Fatal(err)
	}
	if reads["pq-carry"] == before["pq-carry"] || reads["main"] != before["main"] {
		t.Fatalf("moved ref not re-read (or unmoved one was): %v", reads)
	}
}

func TestParseLedgerRefs(t *testing.T) {
	got, err := parseLedgerRefs([]byte(pktAdvert("refs/heads/main", "refs/amadan/ledger/feature/x")))
	if err != nil || len(got) != 1 || got["feature/x"] == "" {
		t.Fatalf("got %v, %v", got, err)
	}
	for _, bad := range []string{"", `{"entries":[]}`, "00ff short", "0000"} {
		if _, err := parseLedgerRefs([]byte(bad)); err == nil {
			t.Errorf("%q parsed", bad)
		}
	}
}

func TestLooksSecret(t *testing.T) {
	for _, s := range []string{"-----BEGIN OPENSSH PRIVATE KEY-----", "token ghp_abcdefghijklmnopqrstuvwxyz0123456789", "STRIPE_KEY=sk_live_abcdefghijklmnop1234",
		"Authorization: Bearer abcdefghijklmnop", "write to someone@example.org", "Zx9Qw2Lp8Rt5Vb3Nm7Kj4Hg6Fd1Sa0Pq9Wx"} {
		if !looksSecret(s) {
			t.Errorf("missed %q", s)
		}
	}
	for _, s := range []string{"Make the previews faster", "run go test ./status -run TestX", "commit b9ca9e01 landed", "⟦redacted: api-key⟧"} {
		if looksSecret(s) {
			t.Errorf("false alarm on %q", s)
		}
	}
}

// ---- carbon -------------------------------------------------------------------------

func TestCarbonGapAndPage(t *testing.T) {
	s := newTestStatus(t)
	if err := s.rebuildCarbon(); err != nil { // the committed carbon.json
		t.Fatal(err)
	}
	// Two weeks after the committed tally ends, with nothing from Amadan.
	var end int64
	s.db.sql.QueryRow(`SELECT MAX(period_end) FROM carbon_built`).Scan(&end)
	later := time.Unix(end, 0).Add(14 * 24 * time.Hour)
	s.now = func() time.Time { return later }
	cv := s.carbon()
	if len(cv.Spans) != 3 || cv.Spans[1].Label != "Estimated" || cv.Spans[1].Tokens <= 0 || cv.Spans[2].Started {
		t.Fatalf("spans %+v", cv.Spans)
	}
	var built float64
	s.db.sql.QueryRow(`SELECT SUM(kg_central) FROM carbon_built`).Scan(&built)
	if cv.Total.Central <= built || !(cv.Total.Low < cv.Total.Central && cv.Total.Central < cv.Total.High) {
		t.Fatalf("totals %+v (built %v)", cv.Total, built)
	}
	var monthTok float64
	for _, m := range cv.Months {
		monthTok += m.Counted + m.Estimated
	}
	if d := monthTok - cv.Tokens; d > 1 || d < -1 {
		t.Fatalf("months sum %v, total %v", monthTok, cv.Tokens)
	}
	code, body := get(t, s, "/carbon")
	for _, want := range []string{"Building Eleven with AI has emitted about", "Not started yet", "Estimated", "Not estimated yet", "Show as a table"} {
		if !strings.Contains(body, want) {
			t.Errorf("carbon page lacks %q", want)
		}
	}
	if code != 200 {
		t.Fatal(code)
	}
	s.cfg.runVcpus, s.cfg.runGrid, s.cfg.runSpaces = "4", "uk", "20"
	if r := s.runEstimate(); !r.Set || r.PerSpace == nil || r.DailyKg.Central <= 0 {
		t.Fatalf("run %+v", r)
	}
}

func TestSpreadKeepsTheTotal(t *testing.T) {
	b := map[time.Time]float64{}
	spread(b, time.Date(2026, 6, 27, 0, 0, 0, 0, time.UTC), time.Date(2026, 8, 3, 0, 0, 0, 0, time.UTC), 370)
	if len(b) != 3 {
		t.Fatalf("buckets %v", b)
	}
	var sum float64
	for _, v := range b {
		sum += v
	}
	if sum < 369.99 || sum > 370.01 {
		t.Fatalf("sum %v", sum)
	}
}

// ---- hardening --------------------------------------------------------------------

func TestHardeningProbe(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			io.WriteString(c, "SSH-2.0-OpenSSH_10.0\r\n")
			c.Close()
		}
	}()
	closed, _ := net.Listen("tcp", "127.0.0.1:0")
	closedAddr := closed.Addr().String()
	closed.Close()
	s := newTestStatus(t)
	s.cfg.boxes = "open-box=" + ln.Addr().String() + ",shut-box=" + closedAddr
	s.runHardening(context.Background())
	var doc struct {
		Boxes []struct {
			Label             string `json:"label"`
			SSHInternetFacing bool   `json:"ssh_internet_facing"`
		} `json:"boxes"`
	}
	if err := json.Unmarshal(s.hardeningJSON(), &doc); err != nil {
		t.Fatal(err)
	}
	if len(doc.Boxes) != 2 || !doc.Boxes[0].SSHInternetFacing || doc.Boxes[1].SSHInternetFacing {
		t.Fatalf("hardening %+v", doc.Boxes)
	}
	if strings.Contains(string(s.hardeningJSON()), "127.0.0.1") || strings.Contains(string(s.hardeningJSON()), "OpenSSH") {
		t.Fatal("an address or a version string was published")
	}
	_, body := get(t, s, "/hardening")
	for _, want := range []string{"SSH answers from the public internet on 1 server.", "SSH open to the internet", "SSH closed to the internet", "open-box"} {
		if !strings.Contains(body, want) {
			t.Errorf("hardening page lacks %q", want)
		}
	}
	if strings.Contains(body, "127.0.0.1") || strings.Contains(body, "OpenSSH") {
		t.Fatal("the hardening page shows an address or a version string")
	}

	// Closed everywhere, with the server's own last report beside it.
	s.cfg.boxes = "shut-box=" + closedAddr + ",also-shut=" + closedAddr
	s.runHardening(context.Background())
	if err := s.db.putArchive("posture/shut-box.json", []byte(`{"root_login":"no","password_auth":"no","auto_updates":"active","wireguard":"up","firewall_active":true,"generated":"2026-11-28T19:07:39Z"}`), t0); err != nil {
		t.Fatal(err)
	}
	_, body = get(t, s, "/hardening")
	for _, want := range []string{"Locked down", "SSH is closed to the public internet on both servers.", "Password login", "28 November 2026"} {
		if !strings.Contains(body, want) {
			t.Errorf("hardening page lacks %q", want)
		}
	}
	if !strings.Contains(string(s.hardeningJSON()), `"firewall_active": true`) {
		t.Error("hardening.json dropped the firewall report")
	}
}

func TestHardeningNotReportedYet(t *testing.T) {
	_, body := get(t, newTestStatus(t), "/hardening")
	if !strings.Contains(body, "No servers are being checked yet.") {
		t.Fatal("an empty box list must say so calmly")
	}
}

func TestSecurityPage(t *testing.T) {
	s := newTestStatus(t)
	_, body := get(t, s, "/security")
	for _, want := range []string{"No known vulnerabilities", "The last scan found no known vulnerabilities", "12 July 2026", "b11771c", "A newer scan has not been published since.", "The promise"} {
		if !strings.Contains(body, want) {
			t.Errorf("security page lacks %q", want)
		}
	}
	if strings.Contains(body, "chip warn big") {
		t.Error("an old scan must not be headlined")
	}
}

// ---- legacy pages, headers, formatting ------------------------------------------

func TestLegacyPagesAndRedirects(t *testing.T) {
	s := newTestStatus(t)
	if code, _ := get(t, s, "/status.css"); code != 404 {
		t.Errorf("the old stylesheet answered %d", code)
	}
	for old, now := range map[string]string{"/hardening.html": "/hardening", "/security.html": "/security", "/ssh.html": "/access", "/prompts.html": "/prompts",
		"/books.html": "/books", "/economics.html": "/economics", "/funding.html": "/funding",
		"/contributors.html": "/contributors", "/music.html": "/music", "/roadmap.html": "/roadmap", "/milestones.html": "/milestones"} {
		rec := httptest.NewRecorder()
		s.handler().ServeHTTP(rec, httptest.NewRequest("GET", old, nil))
		if rec.Code != 301 || rec.Header().Get("Location") != now {
			t.Errorf("%s: %d %v, want 301 to %s", old, rec.Code, rec.Header().Get("Location"), now)
		}
	}
	// An old-style page with no new home is not found, never drawn.
	if err := s.db.putArchive("ledgers/old.html", []byte("<html>old</html>"), t0); err != nil {
		t.Fatal(err)
	}
	if code, body := get(t, s, "/ledgers/old.html"); code != 404 || strings.Contains(body, "<html>old") {
		t.Errorf("archived old page answered %d", code)
	}
	_, layout := get(t, s, "/")
	if strings.Contains(layout, `.html"`) {
		t.Error("the menu still links to an old page")
	}
	// Every native page draws, under the one strict policy.
	for _, p := range []string{"/", "/access", "/prompts", "/carbon", "/problems", "/hardening", "/security", "/books", "/economics", "/funding", "/contributors", "/music", "/roadmap", "/milestones"} {
		rec := httptest.NewRecorder()
		s.handler().ServeHTTP(rec, httptest.NewRequest("GET", p, nil))
		if rec.Code != 200 {
			t.Errorf("%s answered %d", p, rec.Code)
		}
		if csp := rec.Header().Get("Content-Security-Policy"); strings.Contains(csp, "unsafe-inline'; connect") || !strings.Contains(csp, "script-src 'self';") {
			t.Errorf("%s: %q", p, csp)
		}
		if b := rec.Body.String(); strings.Contains(b, `.html"`) || strings.Contains(b, "<script>") {
			t.Errorf("%s links an old page or carries an inline script", p)
		}
	}
	if code, _ := get(t, s, "/economics.json"); code != 200 {
		t.Fatalf("committed JSON: %d", code)
	}
	rec := httptest.NewRecorder()
	s.handler().ServeHTTP(rec, httptest.NewRequest("GET", "/index.html", nil))
	if rec.Code != 301 || rec.Header().Get("Location") != "/" {
		t.Fatalf("index.html redirect: %d %v", rec.Code, rec.Header())
	}
	for _, p := range []string{"/embed.go", "/ssh/README.md"} {
		if code, _ := get(t, s, p); code != 404 {
			t.Errorf("%s answered %d", p, code)
		}
	}
	rec = httptest.NewRecorder()
	s.handler().ServeHTTP(rec, httptest.NewRequest("GET", "/carbon", nil))
	if csp := rec.Header().Get("Content-Security-Policy"); !strings.Contains(csp, "script-src 'self';") {
		t.Fatalf("new pages must not allow inline scripts: %q", csp)
	}
	if code, body := get(t, s, "/healthz"); code != 200 || body != "ok dev" {
		t.Fatalf("healthz %d %q", code, body)
	}
}

func TestFormatting(t *testing.T) {
	cases := map[string]string{
		count(1, "change", "changes"):      "1 change",
		count(2417, "session", "sessions"): "2,417 sessions",
		pct(1):                             "100%",
		pct(0.99999):                       "99.99%",
		msText(180):                        "180 ms",
		msText(6200):                       "6.2 s",
		span(t0, t0.Add(72*time.Minute)):   "1 hour 12 minutes",
		kg(312.4):                          "312 kg",
		kg(0.0007):                         "0.7 g",
		tokens(567104212):                  "567 million",
		tokens(9098065):                    "9.1 million",
		kgRange(57.3, 1712, false):         "57 to 1,700 kg",
		joinAnd([]string{"a", "b", "c"}):   "a, b and c",
	}
	for got, want := range cases {
		if got != want {
			t.Errorf("got %q want %q", got, want)
		}
	}
}

// No page may ever carry an em dash in its copy (AGENTS.md, UI copy).
func TestNoEmDashInTemplates(t *testing.T) {
	names, _ := fsGlob("web/templates/*.html")
	for _, n := range names {
		b, _ := webFS.ReadFile(n)
		if bytes.Contains(b, []byte("—")) {
			t.Errorf("%s has an em dash", n)
		}
	}
}

func fsGlob(p string) ([]string, error) { return fs.Glob(webFS, p) }

func TestUntitledSessionsStillHaveWords(t *testing.T) {
	if title, _ := sessionTitle(registrySession{}); title == "" {
		t.Fatal("a session with no prompt and no summary has an empty title")
	}
	if title, _ := sessionTitle(registrySession{Prompts: 2}); title != "Untitled session" {
		t.Fatalf("got %q", title)
	}
	if personLabel("unknown key") != "Unknown key" || personLabel("Paul Campbell") != "Paul" {
		t.Fatal("person labels")
	}
}

// The hand-over: Amadan usage the built entries already cover is dropped,
// and usage right after them closes the gap, so nothing is estimated.
func TestCarbonHandover(t *testing.T) {
	s := newTestStatus(t)
	if err := s.rebuildCarbon(); err != nil {
		t.Fatal(err)
	}
	var end int64
	s.db.sql.QueryRow(`SELECT MAX(period_end) FROM carbon_built`).Scan(&end)
	s.now = func() time.Time { return time.Unix(end, 0).Add(48 * time.Hour) }
	for i, ts := range []int64{end - 3600, end + 60} {
		if _, err := s.db.sql.Exec(`INSERT INTO usage(entry,ts,branch,session,model,tok_out) VALUES(?,?,?,?,?,?)`,
			fmt.Sprint("u", i), ts, "main", "s", "claude-opus-5", 1000); err != nil {
			t.Fatal(err)
		}
	}
	cv := s.carbon()
	for _, sp := range cv.Spans {
		if sp.Label == "Estimated" {
			t.Fatalf("a gap was estimated: %+v", cv.Spans)
		}
	}
	if last := cv.Spans[len(cv.Spans)-1]; !last.Started || last.Tokens != 1000 {
		t.Fatalf("amadan span %+v, want only the usage after the tally", last)
	}
}

// ---- money pages ------------------------------------------------------------------

func TestMoney(t *testing.T) {
	for cents, want := range map[int64]string{533: "€5.33", 251140: "€2,511.40", 5: "€0.05", 0: "€0.00"} {
		if got := money(cents, "eur"); got != want {
			t.Errorf("money(%d) = %q, want %q", cents, got, want)
		}
	}
	if got := money(280700, "usd"); got != "$2,807.00" {
		t.Errorf("usd: %q", got)
	}
	if got := moneyWhole(30000000, "eur"); got != "€300,000" {
		t.Errorf("whole: %q", got)
	}
	if gbText(1900) != "1.9 TB" || gbText(31) != "31 GB" {
		t.Error("gbText")
	}
	if tierName("friends-year") != "Community & Friends, yearly" || tierName("mystery") != "mystery" {
		t.Error("tierName")
	}
}

func TestBooksPage(t *testing.T) {
	s := newTestStatus(t)
	if _, body := get(t, s, "/books"); !strings.Contains(body, "The books have not been published yet.") {
		t.Fatal("no books feed must say so calmly")
	}
	feed := `{"generated_at":"2026-11-28T12:00:00Z","available":true,"currency":"eur","month":"2026-11",
		"subscriptions":{"active":5,"by_tier":[{"tier":"family","count":4},{"tier":"friends-year","count":1}]},
		"mrr_cents":533,"collected_month_cents":0,"connect":{"gmv_month_cents":900,"commission_month_cents":90},
		"expenses":{"providers":[{"provider":"aws","month_to_date_cents":2807,"currency":"usd"},{"provider":"apple","yearly_cents":9900,"currency":"eur"},{"provider":"nothing","currency":"eur"}]}}`
	if err := s.db.putArchive("books.json", []byte(feed), t0); err != nil {
		t.Fatal(err)
	}
	_, body := get(t, s, "/books")
	for _, want := range []string{"Eleven has 5 active subscriptions, bringing in €5.33 a month.", "Family", "Community &amp; Friends, yearly",
		"Collected in November", "€9.00", "€0.90", "AWS", "$28.07", "Apple Developer", "Yearly", "$28.07 and €99.00"} {
		if !strings.Contains(body, want) {
			t.Errorf("books page lacks %q", want)
		}
	}
	if strings.Contains(body, "nothing") {
		t.Error("a provider with no amount was shown")
	}
}

func TestEconomicsAndFunding(t *testing.T) {
	s := newTestStatus(t)
	_, body := get(t, s, "/economics")
	for _, want := range []string{"The price book", "Family", "€5.50 a year", "per member a year", "per person a year", "About 1.9 TB"} {
		if !strings.Contains(body, want) {
			t.Errorf("economics page lacks %q", want)
		}
	}
	_, body = get(t, s, "/funding")
	for _, want := range []string{"Designed, not adopted", "Nothing on this page is an offer.", "60%", "25%", "15%", "24 months", "12 months",
		"1.5× to 3×", "No series has opened.", `src="/static/funding.js?v=dev"`} {
		if !strings.Contains(body, want) {
			t.Errorf("funding page lacks %q", want)
		}
	}
	if code, js := get(t, s, "/waterfall.js"); code != 200 || !strings.Contains(js, "export function applyQuarter") {
		t.Fatal("the algorithm the simulator imports is not served")
	}
	if code, _ := get(t, s, "/static/funding.js"); code != 200 {
		t.Fatal("simulator script missing")
	}
}

func TestLedgerAndPlanPages(t *testing.T) {
	s := newTestStatus(t)
	_, body := get(t, s, "/contributors")
	for _, want := range []string{"contributors build Eleven", "people and", "AI models", "Paul Campbell", "534 commits", `src="data:image/`} {
		if !strings.Contains(body, want) {
			t.Errorf("contributors page lacks %q", want)
		}
	}
	_, body = get(t, s, "/music")
	for _, want := range []string{"30 tracks were played while Eleven was built, by 18 artists.", "July 2026", "https://song.link/i/1440788554", "Stevie Wonder", "21 July 2026"} {
		if !strings.Contains(body, want) {
			t.Errorf("music page lacks %q", want)
		}
	}
	_, body = get(t, s, "/roadmap")
	for _, want := range []string{"4 pieces of V1 are being built now, and 2 are already live.", "After V1", "20 July 2026"} {
		if !strings.Contains(body, want) {
			t.Errorf("roadmap page lacks %q", want)
		}
	}
	_, body = get(t, s, "/milestones")
	for _, want := range []string{"14 moments from building Eleven, starting on 27 June 2026.", `href="/prompts/s/d44f1f0e-f363-48f3-a231-7faeba75a1aa"`, "The session is withheld for security."} {
		if !strings.Contains(body, want) {
			t.Errorf("milestones page lacks %q", want)
		}
	}
	if dataImage("data:image/svg+xml;base64,AAAA") != "" || dataImage(`data:image/png;base64,AA"onload`) != "" {
		t.Error("dataImage let an unsafe image through")
	}
}

// No Go-written page copy may carry an em dash either.
func TestNoEmDashInWrittenCopy(t *testing.T) {
	for _, m := range milestones {
		if strings.Contains(m.Title+m.Body, "—") {
			t.Errorf("milestone %q has an em dash", m.Title)
		}
	}
	for _, tr := range append(append([]track{}, roadmapTracks...), roadmapAfter...) {
		if strings.Contains(tr.Title+tr.Detail+tr.Body+tr.Word, "—") {
			t.Errorf("roadmap %q has an em dash", tr.Title)
		}
	}
}
