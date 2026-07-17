package main

// 🤖 The server half of the sealed search index (docs/sealed-search-index.md)
// is deliberately tiny: one bulk feed of the same ciphertext rows the
// conversation endpoints already serve, paged by rowid so the browser's
// indexer can walk the corpus incrementally. Everything interesting —
// tokenizing, the index, the queries — happens client-side; no term, query,
// or match ever reaches this process. Serving blobs in bulk grants the
// server no new knowledge, and search gains no server surface.

import (
	"encoding/json"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

func (s *Server) handleIndexFeed(w http.ResponseWriter, r *http.Request, m *Member) {
	q := r.URL.Query()
	sinceMsg, _ := strconv.ParseInt(q.Get("since_message"), 10, 64)
	sinceCom, _ := strconv.ParseInt(q.Get("since_comment"), 10, 64)
	limit, _ := strconv.Atoi(q.Get("limit"))
	if limit <= 0 || limit > 1000 {
		limit = 500
	}

	type feedMessage struct {
		ID             int64  `json:"id"`
		ConversationID int64  `json:"conversation_id"`
		Inbound        bool   `json:"inbound"`
		MemberID       int64  `json:"member_id,omitempty"`
		Sealed         string `json:"sealed"`
		SentAt         int64  `json:"sent_at"`
	}
	msgs := []feedMessage{}
	convIDs := map[int64]bool{}
	rows, err := s.db.Query(`SELECT id,conversation_id,inbound,COALESCE(member_id,0),sealed,sent_at
		FROM messages WHERE id>? ORDER BY id LIMIT ?`, sinceMsg, limit)
	if err != nil {
		http.Error(w, "query failed", http.StatusInternalServerError)
		return
	}
	for rows.Next() {
		var fm feedMessage
		var inbound int
		rows.Scan(&fm.ID, &fm.ConversationID, &inbound, &fm.MemberID, &fm.Sealed, &fm.SentAt)
		fm.Inbound = inbound == 1
		msgs = append(msgs, fm)
		convIDs[fm.ConversationID] = true
	}
	rows.Close()

	type feedComment struct {
		ID             int64  `json:"id"`
		ConversationID int64  `json:"conversation_id"`
		MemberID       int64  `json:"member_id"`
		Sealed         string `json:"sealed"`
		CreatedAt      int64  `json:"created_at"`
	}
	comments := []feedComment{}
	rows, err = s.db.Query(`SELECT id,conversation_id,member_id,sealed,created_at
		FROM comments WHERE id>? ORDER BY id LIMIT ?`, sinceCom, limit)
	if err != nil {
		http.Error(w, "query failed", http.StatusInternalServerError)
		return
	}
	for rows.Next() {
		var fc feedComment
		rows.Scan(&fc.ID, &fc.ConversationID, &fc.MemberID, &fc.Sealed, &fc.CreatedAt)
		comments = append(comments, fc)
		convIDs[fc.ConversationID] = true
	}
	rows.Close()

	// Sealed subjects for every conversation the page touched, so results can
	// render titles from the local ciphertext store without extra trips.
	type feedConv struct {
		ID            int64  `json:"id"`
		SubjectSealed string `json:"subject_sealed"`
	}
	convs := []feedConv{}
	if len(convIDs) > 0 {
		ids := make([]any, 0, len(convIDs))
		ph := make([]string, 0, len(convIDs))
		for id := range convIDs {
			ids = append(ids, id)
			ph = append(ph, "?")
		}
		rows, err = s.db.Query(`SELECT id,subject_sealed FROM conversations WHERE id IN (`+strings.Join(ph, ",")+`)`, ids...)
		if err == nil {
			for rows.Next() {
				var fc feedConv
				rows.Scan(&fc.ID, &fc.SubjectSealed)
				convs = append(convs, fc)
			}
			rows.Close()
		}
	}

	writeJSON(w, map[string]any{
		"messages":      msgs,
		"comments":      comments,
		"conversations": convs,
		"done":          len(msgs) < limit && len(comments) < limit,
	})
}

// ---- server-key mode: server-side search -----------------------------------------
// Only exists when JELLY_TEAM_KEY is in the environment (docs/jelly-on-eleven.md
// "Server-key mode"): the server holds the team key, so it can do what the
// sealed posture forbids — decrypt and grep everything, fast, with no index
// on disk. Decrypted text lives only in an in-process cache (blobs are
// immutable once written, so entries never go stale); the database at rest
// stays ciphertext either way. Matching mirrors searchcore.js: word-prefix
// AND over the same docText fields, so both search modes agree.

type openedDoc struct {
	Text string `json:"t"`
	Who  string `json:"w"`
}

const openCacheMax = 200_000

// openDoc decrypts one sealed blob into (searchable text, display author),
// through the cache. kind "m" = message payload, "c" = comment, "s" = subject.
func (s *Server) openDoc(kind, sealed string) openedDoc {
	if sealed == "" || s.teamPriv == nil {
		return openedDoc{}
	}
	cacheKey := kind + ":" + sealed
	s.openMu.Lock()
	if s.openCache == nil {
		s.openCache = map[string]string{}
	}
	if raw, ok := s.openCache[cacheKey]; ok {
		s.openMu.Unlock()
		var d openedDoc
		json.Unmarshal([]byte(raw), &d)
		return d
	}
	s.openMu.Unlock()

	var d openedDoc
	if pt, err := openSealed(s.teamPriv, sealed); err == nil {
		var p struct {
			Subject string      `json:"subject"`
			Text    string      `json:"text"`
			HTML    string      `json:"html"`
			From    emailAddr   `json:"from"`
			To      []emailAddr `json:"to"`
			Cc      []emailAddr `json:"cc"`
		}
		if json.Unmarshal(pt, &p) == nil {
			body := p.Text
			if body == "" && p.HTML != "" {
				body = strings.TrimSpace(reSpace.ReplaceAllString(reTags.ReplaceAllString(p.HTML, " "), " "))
			}
			parts := []string{p.Subject, body}
			for _, a := range append([]emailAddr{p.From}, append(p.To, p.Cc...)...) {
				parts = append(parts, a.Name, a.Email)
			}
			d.Text = strings.TrimSpace(strings.Join(parts, " "))
			d.Who = firstNonEmpty(p.From.Name, p.From.Email)
		}
	}
	blob, _ := json.Marshal(d)
	s.openMu.Lock()
	if len(s.openCache) >= openCacheMax {
		s.openCache = map[string]string{} // crude reset beats unbounded growth
	}
	s.openCache[cacheKey] = string(blob)
	s.openMu.Unlock()
	return d
}

var reWord = regexp.MustCompile(`[\p{L}\p{N}]+`)

// matchesAllTerms: word-prefix AND, searchcore.js's matcher in Go.
func matchesAllTerms(queryTerms []string, text string) bool {
	tokens := reWord.FindAllString(strings.ToLower(text), -1)
	for _, qt := range queryTerms {
		hit := false
		for _, tok := range tokens {
			if strings.HasPrefix(tok, qt) {
				hit = true
				break
			}
		}
		if !hit {
			return false
		}
	}
	return true
}

// searchSnippet mirrors searchcore.js's snippet(): before/match/after around
// the first query-term hit, for <mark> rendering without innerHTML.
func searchSnippet(text string, queryTerms []string) (before, match, after string) {
	lower := strings.ToLower(text)
	best, blen := -1, 0
	for _, qt := range queryTerms {
		if at := strings.Index(lower, qt); at >= 0 && (best == -1 || at < best) {
			best, blen = at, len(qt)
		}
	}
	if best == -1 {
		if len(text) > 90 {
			return text[:90], "", ""
		}
		return text, "", ""
	}
	start := best - 30
	if start < 0 {
		start = 0
	}
	end := best + blen + 90
	if end > len(text) {
		end = len(text)
	}
	before = text[start:best]
	if start > 0 {
		before = "…" + before
	}
	after = text[best+blen : end]
	if end < len(text) {
		after += "…"
	}
	return before, text[best : best+blen], after
}

func (s *Server) handleServerSearch(w http.ResponseWriter, r *http.Request, m *Member) {
	if s.teamPriv == nil {
		http.Error(w, "server-side search needs server-key mode (JELLY_TEAM_KEY)", http.StatusNotFound)
		return
	}
	started := time.Now()
	terms := reWord.FindAllString(strings.ToLower(r.URL.Query().Get("q")), -1)
	if len(terms) == 0 {
		writeJSON(w, map[string]any{"groups": []any{}, "scanned": 0, "ms": 0})
		return
	}

	type hit struct {
		Kind   string `json:"kind"` // message | note
		ID     int64  `json:"id"`
		Who    string `json:"who"`
		At     int64  `json:"at"`
		Before string `json:"before"`
		Match  string `json:"match"`
		After  string `json:"after"`
	}
	type group struct {
		ConversationID int64  `json:"conversation_id"`
		Subject        string `json:"subject"`
		At             int64  `json:"at"`
		Hits           []hit  `json:"hits"`
	}
	byConv := map[int64]*group{}
	scanned := 0

	// One connection, single writer: prefetch member names — a query inside
	// an open rows cursor would deadlock on the connection.
	names := map[int64]string{}
	if nrows, err := s.db.Query(`SELECT id,name FROM members`); err == nil {
		for nrows.Next() {
			var id int64
			var name string
			nrows.Scan(&id, &name)
			names[id] = name
		}
		nrows.Close()
	}

	rows, err := s.db.Query(`SELECT id,conversation_id,inbound,COALESCE(member_id,0),sealed,sent_at FROM messages ORDER BY sent_at DESC`)
	if err == nil {
		for rows.Next() {
			var id, convID, memberID, at int64
			var inbound int
			var sealed string
			rows.Scan(&id, &convID, &inbound, &memberID, &sealed, &at)
			scanned++
			d := s.openDoc("m", sealed)
			if d.Text == "" || !matchesAllTerms(terms, d.Text) {
				continue
			}
			who := d.Who
			if inbound == 0 {
				who = names[memberID]
			}
			b, mt, a := searchSnippet(d.Text, terms)
			g := byConv[convID]
			if g == nil {
				g = &group{ConversationID: convID}
				byConv[convID] = g
			}
			if at > g.At {
				g.At = at
			}
			if len(g.Hits) < 5 {
				g.Hits = append(g.Hits, hit{Kind: "message", ID: id, Who: who, At: at, Before: b, Match: mt, After: a})
			}
		}
		rows.Close()
	}

	rows, err = s.db.Query(`SELECT id,conversation_id,member_id,sealed,created_at FROM comments ORDER BY created_at DESC`)
	if err == nil {
		for rows.Next() {
			var id, convID, memberID, at int64
			var sealed string
			rows.Scan(&id, &convID, &memberID, &sealed, &at)
			scanned++
			d := s.openDoc("c", sealed)
			who := names[memberID]
			full := d.Text + " " + who
			if d.Text == "" || !matchesAllTerms(terms, full) {
				continue
			}
			b, mt, a := searchSnippet(d.Text, terms)
			g := byConv[convID]
			if g == nil {
				g = &group{ConversationID: convID}
				byConv[convID] = g
			}
			if at > g.At {
				g.At = at
			}
			if len(g.Hits) < 5 {
				g.Hits = append(g.Hits, hit{Kind: "note", ID: id, Who: who, At: at, Before: b, Match: mt, After: a})
			}
		}
		rows.Close()
	}

	groups := make([]*group, 0, len(byConv))
	for convID, g := range byConv {
		var subjSealed string
		s.db.QueryRow(`SELECT subject_sealed FROM conversations WHERE id=?`, convID).Scan(&subjSealed)
		g.Subject = firstNonEmpty(s.openDoc("s", subjSealed).Text, "(no subject)")
		groups = append(groups, g)
	}
	sort.Slice(groups, func(i, j int) bool { return groups[i].At > groups[j].At })
	if len(groups) > 50 {
		groups = groups[:50]
	}
	writeJSON(w, map[string]any{
		"groups":  groups,
		"scanned": scanned,
		"ms":      time.Since(started).Milliseconds(),
	})
}
