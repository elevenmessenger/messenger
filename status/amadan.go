package main

// 🤖 Reading the prompt ledger from Amadan, where it accrues from now on.
//
// Amadan keeps a repo's prompt ledger as git commits under
// refs/amadan/ledger/<branch>; its API reads one branch at a time, newest
// first, for any member holding a bearer token (GET
// /api/v1/repos/{ns}/{repo}/branches/{name}/ledger?limit&before). The status
// app holds an agent token with the `reader` role (AMADAN_TOKEN, sealed on
// Carloku) and reads the ledger once an hour, stopping on each branch at the
// first entry it has already stored.
//
// Which branches: a prompt is recorded on whatever branch the session was
// on, which is nearly always a feature branch, so reading main alone showed
// almost nothing. There is no whole-repo export yet (filed on Amadan), so the
// app lists the ledger refs (refs/amadan/ledger/<branch>) from the repo's
// git ref advertisement, the same list `git ls-remote` prints, and reads a
// branch only when its ref has moved since the last read. The branches in
// LCHAT_STATUS_AMADAN_BRANCHES (default "main") are always read, so a failed
// listing still leaves the page fed from those.
//
// Usage entries carry the token counts the carbon tally sums. Today's API
// leaves the counts out of its entry shape (filed on Amadan too); the reader
// takes them the moment they appear, and until then the carbon page says the
// counted half has not started.
//
// Fail closed: a session whose text trips a credential detector is never
// published (published=0 keeps it as a count, with no text). Amadan's own
// redaction is manual, so this is the only automatic check between a pasted
// key and the public page.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

type amadanEntry struct {
	ID       string `json:"id"`
	Type     string `json:"type"`
	TS       string `json:"ts"`
	Author   string `json:"author"`
	Session  string `json:"session"`
	Model    string `json:"model"`
	Text     string `json:"text"`
	Withheld bool   `json:"withheld"`
	Tokens   *struct {
		In        int64 `json:"in"`
		CacheRead int64 `json:"cache_read"`
		CacheNew  int64 `json:"cache_new"`
		Out       int64 `json:"out"`
	} `json:"tokens"`
}

func (s *Server) pollAmadan(ctx context.Context) error {
	if s.cfg.amadanToken == "" {
		return nil // not configured yet: the page says so
	}
	branches := map[string]string{} // branch -> ledger ref sha ("" = unknown, always read)
	for _, br := range s.cfg.amadanBranches {
		branches[br] = ""
	}
	refs, err := s.listLedgerRefs(ctx)
	if err != nil {
		log.Printf("status: amadan: listing ledger branches: %v (reading %s only)", err, strings.Join(s.cfg.amadanBranches, ","))
	}
	for br, sha := range refs {
		branches[br] = sha
	}
	names := make([]string, 0, len(branches))
	for br := range branches {
		names = append(names, br)
	}
	sort.Strings(names)
	var errs []error
	for _, br := range names {
		sha := branches[br]
		if sha != "" && s.db.get("amadan.ref."+br) == sha {
			continue // nothing new on this branch since the last read
		}
		if err := s.pollAmadanBranch(ctx, br); err != nil {
			// One bad branch (deleted between listing and reading, say)
			// must not starve the rest.
			errs = append(errs, fmt.Errorf("branch %s: %w", br, err))
			continue
		}
		if sha != "" {
			s.db.set("amadan.ref."+br, sha)
		}
	}
	if len(errs) < len(names) {
		s.db.setTime("amadan.last", s.now())
	}
	if err := s.rebuildAmadanSessions(); err != nil {
		errs = append(errs, err)
	}
	return errors.Join(errs...)
}

// listLedgerRefs reads the repo's git ref advertisement (GET
// <repo>/info/refs?service=git-upload-pack) and returns each ledger branch
// with its ref's sha. It sends no credential: the reader token is granted
// for the API, and Amadan's git side takes PATs only, so a public repo
// answers anonymously and a private one fails here, which the caller treats
// as "read the configured branches".
func (s *Server) listLedgerRefs(ctx context.Context) (map[string]string, error) {
	u := fmt.Sprintf("%s/%s/info/refs?service=git-upload-pack", strings.TrimRight(s.cfg.amadanURL, "/"), s.cfg.amadanRepo)
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	req.Header.Set("User-Agent", "eleven-status/"+buildVersion)
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return nil, err
	}
	return parseLedgerRefs(body)
}

const ledgerRefPrefix = "refs/amadan/ledger/"

// parseLedgerRefs walks a smart-HTTP ref advertisement: pkt-lines, each a
// 4-hex-digit length (counting itself) then "<sha> <ref>", the first one
// carrying capabilities after a NUL; "0000" is a flush between sections.
func parseLedgerRefs(b []byte) (map[string]string, error) {
	out := map[string]string{}
	sawRef := false
	for len(b) > 0 {
		if len(b) < 4 {
			return nil, errors.New("truncated pkt-line")
		}
		n, err := strconv.ParseUint(string(b[:4]), 16, 16)
		if err != nil {
			return nil, errors.New("not a git ref advertisement")
		}
		if n == 0 {
			b = b[4:]
			continue
		}
		if n < 4 || int(n) > len(b) {
			return nil, errors.New("bad pkt-line length")
		}
		line := string(b[4:n])
		b = b[n:]
		if i := strings.IndexByte(line, 0); i >= 0 {
			line = line[:i]
		}
		sha, ref, ok := strings.Cut(strings.TrimRight(line, "\n"), " ")
		if !ok || len(sha) != 40 {
			continue // the "# service=" banner
		}
		sawRef = true
		if br, ok := strings.CutPrefix(ref, ledgerRefPrefix); ok && br != "" && !strings.HasSuffix(br, "^{}") {
			out[br] = sha
		}
	}
	if !sawRef {
		return nil, errors.New("no refs advertised")
	}
	return out, nil
}

func (s *Server) pollAmadanBranch(ctx context.Context, branch string) error {
	before := ""
	for page := 0; page < 200; page++ {
		u := fmt.Sprintf("%s/api/v1/repos/%s/branches/%s/ledger?limit=200", strings.TrimRight(s.cfg.amadanURL, "/"),
			s.cfg.amadanRepo, url.PathEscape(branch))
		if before != "" {
			u += "&before=" + url.QueryEscape(before)
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		req.Header.Set("Authorization", "Bearer "+s.cfg.amadanToken)
		req.Header.Set("User-Agent", "eleven-status/"+buildVersion)
		resp, err := s.client.Do(req)
		if err != nil {
			return err
		}
		var doc struct {
			Entries   []amadanEntry `json:"entries"`
			Truncated bool          `json:"truncated"`
		}
		err = json.NewDecoder(resp.Body).Decode(&doc)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return fmt.Errorf("HTTP %d", resp.StatusCode)
		}
		if err != nil {
			return err
		}
		if len(doc.Entries) == 0 {
			return nil
		}
		for _, e := range doc.Entries {
			var n int
			_ = s.db.sql.QueryRow(`SELECT COUNT(*) FROM amadan_entries WHERE entry=?`, e.ID).Scan(&n)
			if n > 0 {
				return nil // everything older is already stored
			}
			ts, _ := time.Parse(time.RFC3339, e.TS)
			if _, err := s.db.sql.Exec(`INSERT OR IGNORE INTO amadan_entries(entry,branch,ts,type,author,session,model,text,withheld) VALUES(?,?,?,?,?,?,?,?,?)`,
				e.ID, branch, ts.Unix(), e.Type, e.Author, e.Session, e.Model, e.Text, e.Withheld); err != nil {
				return err
			}
			if e.Type == "usage" && e.Tokens != nil {
				if _, err := s.db.sql.Exec(`INSERT OR IGNORE INTO usage(entry,ts,branch,session,model,tok_in,tok_cache_read,tok_cache_new,tok_out) VALUES(?,?,?,?,?,?,?,?,?)`,
					e.ID, ts.Unix(), branch, e.Session, e.Model, e.Tokens.In, e.Tokens.CacheRead, e.Tokens.CacheNew, e.Tokens.Out); err != nil {
					return err
				}
			}
			before = e.ID
		}
	}
	return nil
}

// rebuildAmadanSessions folds stored entries into prompt_sessions rows.
func (s *Server) rebuildAmadanSessions() error {
	rows, err := s.db.sql.Query(`SELECT entry, branch, ts, type, author, session, model, text, withheld FROM amadan_entries WHERE session != '' ORDER BY ts`)
	if err != nil {
		return err
	}
	type sess struct {
		id, branch, author string
		models             map[string]bool
		start, end         int64
		prompts            []string
		promptTS           []int64
		withheld, leak     bool
		out                int64
	}
	by := map[string]*sess{}
	var order []string
	for rows.Next() {
		var id, branch, typ, author, session, model, text string
		var ts int64
		var withheld bool
		if rows.Scan(&id, &branch, &ts, &typ, &author, &session, &model, &text, &withheld) != nil {
			continue
		}
		x := by[session]
		if x == nil {
			x = &sess{id: session, branch: branch, author: author, models: map[string]bool{}, start: ts}
			by[session] = x
			order = append(order, session)
		}
		x.end = ts
		if model != "" {
			x.models[model] = true
		}
		if withheld {
			x.withheld = true
		}
		if looksSecret(text) {
			x.leak = true
		}
		if typ == "prompt" {
			x.prompts = append(x.prompts, text)
			x.promptTS = append(x.promptTS, ts)
		}
	}
	rows.Close()
	urows, err := s.db.sql.Query(`SELECT session, SUM(tok_out) FROM usage GROUP BY session`)
	if err == nil {
		for urows.Next() {
			var sid string
			var out int64
			if urows.Scan(&sid, &out) == nil && by[sid] != nil {
				by[sid].out = out
			}
		}
		urows.Close()
	}
	tx, err := s.db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM prompts WHERE session IN (SELECT id FROM prompt_sessions WHERE origin='amadan')`); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM prompt_sessions WHERE origin='amadan'`); err != nil {
		return err
	}
	for _, sid := range order {
		x := by[sid]
		models := make([]string, 0, len(x.models))
		for m := range x.models {
			models = append(models, m)
		}
		sort.Strings(models)
		withheld, title := "", ""
		switch {
		case x.withheld:
			withheld = "withheld"
		case x.leak:
			withheld = "held-check" // a detector fired: held until it is redacted
		case len(x.prompts) > 0:
			title = shorten(x.prompts[0], 90)
		}
		var out any
		if x.out > 0 {
			out = x.out
		}
		if _, err := tx.Exec(`INSERT OR REPLACE INTO prompt_sessions(id,contributor,started,ended,models,prompts,redactions,title,link,link_title,withheld,transcript,out_tokens,origin)
			VALUES(?,?,?,?,?,?,0,?,'','',?,'',?,'amadan')`,
			sid, s.handleFor(x.author), x.start, x.end, strings.Join(models, ","), len(x.prompts), title, withheld, out); err != nil {
			return err
		}
		if withheld != "" {
			continue
		}
		for i, p := range x.prompts {
			if _, err := tx.Exec(`INSERT OR REPLACE INTO prompts(session,n,ts,text) VALUES(?,?,?,?)`, sid, i+1, x.promptTS[i], p); err != nil {
				return err
			}
		}
	}
	return tx.Commit()
}

// handleFor maps an Amadan author (a keymail address or git email) to the
// public handle of web/status/ssh-operators.json's people. Addresses are
// never published: an unknown author is "A contributor".
func (s *Server) handleFor(author string) string {
	a := strings.ToLower(strings.TrimSpace(author))
	if h, ok := s.cfg.handles[a]; ok {
		return h
	}
	return "A contributor"
}

// ---- the credential detectors ---------------------------------------------------

var secretRes = []*regexp.Regexp{
	regexp.MustCompile(`-----BEGIN [A-Z ]*PRIVATE KEY-----`),
	regexp.MustCompile(`\bAKIA[0-9A-Z]{16}\b`),
	regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{30,}\b`),
	regexp.MustCompile(`\bgithub_pat_[A-Za-z0-9_]{40,}\b`),
	regexp.MustCompile(`\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}\b`),
	regexp.MustCompile(`\b[rs]k_(?:live|test)_[A-Za-z0-9]{16,}\b`),
	regexp.MustCompile(`\bxox[abprs]-[A-Za-z0-9-]{10,}\b`),
	regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b`),
	regexp.MustCompile(`(?i)\bauthorization:\s*(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{12,}`),
	regexp.MustCompile(`(?i)\b[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY)\s*[=:]\s*["']?[^\s"'⟦]{8,}`),
	regexp.MustCompile(`[#?&](?:token|key|secret|sig|password)=[A-Za-z0-9._~%-]{12,}`),
	regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`),
}

var longTokenRe = regexp.MustCompile(`[A-Za-z0-9+/_=-]{32,}`)

// looksSecret reports whether text holds something shaped like a credential
// or an email address. It errs towards holding a session back: a false
// alarm costs a redaction, a miss costs a leaked key.
func looksSecret(text string) bool {
	for _, re := range secretRes {
		if re.MatchString(text) {
			return true
		}
	}
	for _, m := range longTokenRe.FindAllString(text, -1) {
		if entropy(m) > 4.2 && hasMix(m) {
			return true
		}
	}
	return false
}

func entropy(s string) float64 {
	var counts [256]int
	for i := 0; i < len(s); i++ {
		counts[s[i]]++
	}
	var h float64
	n := float64(len(s))
	for _, c := range counts {
		if c > 0 {
			p := float64(c) / n
			h -= p * log2(p)
		}
	}
	return h
}

func hasMix(s string) bool {
	var lower, upper, digit bool
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z':
			lower = true
		case r >= 'A' && r <= 'Z':
			upper = true
		case r >= '0' && r <= '9':
			digit = true
		}
	}
	return digit && (lower || upper)
}
