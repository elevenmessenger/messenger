package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"lchat/internal/bot"
)

// TestBuilderDiscoversFeeds pins the regular-person path: the member names a
// SITE, never a feed URL. The builder calls discover_feeds, the sidecar reads
// the feed links out of the site's own HTML, the model gets them back as a
// tool_result mid-conversation (the brain's bounded result-tool loop), and
// the eventual draft's sources are the discovered URLs.
func TestBuilderDiscoversFeeds(t *testing.T) {
	t.Setenv("LCHAT_BOT_ALLOW_PRIVATE_FETCH", "1")
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte(`<html><head><link rel="alternate" type="application/rss+xml" href="/news/rss.xml"></head></html>`))
	}))
	defer site.Close()
	feedURL := site.URL + "/news/rss.xml"

	claude := newScriptedAnthropic(t,
		// [0] the model doesn't know this site's feed → discovers.
		map[string]any{"content": []map[string]any{
			{"type": "tool_use", "id": "tu_d", "name": "discover_feeds", "input": map[string]any{"site": site.URL}},
		}, "stop_reason": "tool_use"},
		// [1] with the tool_result in hand, propose the draft using it.
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Found their feed — here's the design."},
			{"type": "tool_use", "id": "tu_c", "name": "create_bot", "input": map[string]any{
				"name": "Newsy", "glyph": "🗞", "description": "Your daily local-news digest",
				"every": "1s", "task_prompt": "Summarise the latest items.",
				"sources": []string{feedURL},
			}},
		}, "stop_reason": "tool_use"},
		// [2] the drafting table's dry run.
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "PREVIEW: two stories today."},
		}, "stop_reason": "end_turn"},
	)
	t.Setenv("ANTHROPIC_BASE_URL", claude.srv.URL)

	ts, s := newTestServer(t)
	enableMemberBots(t, ts.URL)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	vetAgent(t, s, eleven.Token)

	dir := t.TempDir()
	if err := eleven.Save(filepath.Join(dir, "eleven.session.json")); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	ready := 0
	sv := &bot.Supervisor{Base: ts.URL, Dir: dir, AIKey: "test-key", Logf: t.Logf,
		Ready: func(string) { mu.Lock(); ready++; mu.Unlock() }}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go sv.Run(ctx)
	waitFor(t, "eleven ready", func() bool { mu.Lock(); defer mu.Unlock(); return ready > 0 })

	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, eleven)
	postAs(t, ts.URL, owner, dmID, dmKey, "Make me a news bot for "+site.URL)

	waitFor(t, "consent chip with discovered source", func() bool {
		for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
			for _, a := range r.Actions {
				if a["type"] == "create_bot" {
					return true
				}
			}
		}
		return false
	})
	var chip map[string]any
	for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
		for _, a := range r.Actions {
			if a["type"] == "create_bot" {
				chip = a
			}
		}
	}
	spec, _ := chip["spec"].(map[string]any)
	raw, _ := json.Marshal(spec)
	if !strings.Contains(string(raw), feedURL) {
		t.Fatalf("draft sources must be the DISCOVERED feed: %s", raw)
	}

	// The round-trip really happened: request [1] carried the tool_result with
	// the advertised feed.
	claude.mu.Lock()
	defer claude.mu.Unlock()
	if len(claude.requests) < 2 {
		t.Fatalf("expected the discovery round-trip, got %d calls", len(claude.requests))
	}
	second, _ := json.Marshal(claude.requests[1]["messages"])
	if !strings.Contains(string(second), "feeds advertised by the site") || !strings.Contains(string(second), feedURL) {
		t.Fatalf("second call missing the discovery tool_result: %s", second)
	}
}
