package main

import (
	"fmt"
	"strings"
	"testing"
)

// The index feed is the sealed search index's only server surface — assert it
// pages by rowid, stays ciphertext-only, and terminates.
func TestIndexFeed(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	for i := 1; i <= 5; i++ {
		postWebhook(t, ts, postmarkPayload(fmt.Sprintf("f%d@ext", i), "", "",
			"carlos@construccion.test", fmt.Sprintf("Feed test %d", i), "portable hole feedback"))
	}
	sealed, _ := sealJSON(s.teamPub(), map[string]string{"text": "internal note"})
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations LIMIT 1`).Scan(&convID)
	s.db.Exec(`INSERT INTO comments(conversation_id,member_id,sealed,created_at) VALUES(?,?,?,?)`, convID, 1, sealed, now())

	type feed struct {
		Messages []struct {
			ID             int64  `json:"id"`
			ConversationID int64  `json:"conversation_id"`
			Sealed         string `json:"sealed"`
			SentAt         int64  `json:"sent_at"`
		} `json:"messages"`
		Comments []struct {
			ID     int64  `json:"id"`
			Sealed string `json:"sealed"`
		} `json:"comments"`
		Conversations []struct {
			ID            int64  `json:"id"`
			SubjectSealed string `json:"subject_sealed"`
		} `json:"conversations"`
		Done bool `json:"done"`
	}

	var page feed
	getJSON(t, ts.URL+"/api/index-feed?limit=3", tok, &page)
	if len(page.Messages) != 3 || page.Done {
		t.Fatalf("first page: %d messages, done=%v", len(page.Messages), page.Done)
	}
	if len(page.Conversations) == 0 {
		t.Fatal("first page carried no conversation subjects")
	}
	for _, m := range page.Messages {
		if strings.Contains(m.Sealed, "portable") || strings.Contains(m.Sealed, "Feed test") {
			t.Fatal("feed leaked plaintext")
		}
	}

	var page2 feed
	getJSON(t, fmt.Sprintf("%s/api/index-feed?since_message=%d&limit=100", ts.URL, page.Messages[2].ID), tok, &page2)
	if len(page2.Messages) != 2 || len(page2.Comments) != 1 || !page2.Done {
		t.Fatalf("second page: %d messages, %d comments, done=%v", len(page2.Messages), len(page2.Comments), page2.Done)
	}
	if page2.Messages[0].ID <= page.Messages[2].ID {
		t.Fatal("paging did not advance past the watermark")
	}

	// Fully caught up: an empty page that says so.
	var page3 feed
	getJSON(t, fmt.Sprintf("%s/api/index-feed?since_message=%d&since_comment=%d", ts.URL, page2.Messages[1].ID, page2.Comments[0].ID), tok, &page3)
	if len(page3.Messages) != 0 || len(page3.Comments) != 0 || !page3.Done {
		t.Fatalf("caught-up page: %+v", page3)
	}
}
