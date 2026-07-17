package main

import (
	"strconv"
	"testing"
)

// Pins the scoped change feed: conversation mutations name their conversation,
// structural mutations flag boot, and a caught-up client gets nothing.
func TestScopedUpdates(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	seq0 := s.changeSeq()

	postWebhook(t, ts, postmarkPayload("u1@ext", "", "", "carlos@construccion.test", "Scoped", "hello"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	var upd struct {
		Seq           int64   `json:"seq"`
		Conversations []int64 `json:"conversations"`
		Boot          bool    `json:"boot"`
	}
	getJSON(t, ts.URL+"/api/updates?since=0", tok, &upd)
	if len(upd.Conversations) != 1 || upd.Conversations[0] != convID || upd.Boot {
		t.Fatalf("ingest change misscoped: %+v (seq0=%d)", upd, seq0)
	}

	// Structural change → boot flag, no conversation noise.
	prev := upd.Seq
	resp := postJSON(t, ts.URL+"/api/labels", tok, map[string]string{"name": "Fresh", "color": "mint"})
	resp.Body.Close()
	getJSON(t, ts.URL+"/api/updates?since="+itoa(prev), tok, &upd)
	if !upd.Boot || len(upd.Conversations) != 0 {
		t.Fatalf("label change misscoped: %+v", upd)
	}

	// Caught up → empty.
	getJSON(t, ts.URL+"/api/updates?since="+itoa(upd.Seq), tok, &upd)
	if upd.Boot || len(upd.Conversations) != 0 {
		t.Fatalf("caught-up client got changes: %+v", upd)
	}
}

func itoa(n int64) string { return strconv.FormatInt(n, 10) }
