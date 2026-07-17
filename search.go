package main

// 🤖 The server half of the sealed search index (docs/sealed-search-index.md)
// is deliberately tiny: one bulk feed of the same ciphertext rows the
// conversation endpoints already serve, paged by rowid so the browser's
// indexer can walk the corpus incrementally. Everything interesting —
// tokenizing, the index, the queries — happens client-side; no term, query,
// or match ever reaches this process. Serving blobs in bulk grants the
// server no new knowledge, and search gains no server surface.

import (
	"net/http"
	"strconv"
	"strings"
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
