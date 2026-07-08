package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// scriptedAnthropic serves a fixed sequence of Messages-API responses and
// records every request, so a multi-turn tool loop can be pinned end to end.
type scriptedAnthropic struct {
	srv      *httptest.Server
	mu       sync.Mutex
	requests []map[string]any
	script   []map[string]any // one response body per call, in order
	failAt   map[int]int      // call index → HTTP status to fail with
}

func newScriptedAnthropic(t *testing.T, script ...map[string]any) *scriptedAnthropic {
	f := &scriptedAnthropic{script: script}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req map[string]any
		json.NewDecoder(r.Body).Decode(&req)
		f.mu.Lock()
		f.requests = append(f.requests, req)
		i := len(f.requests) - 1
		status := f.failAt[i]
		f.mu.Unlock()
		if status != 0 {
			w.WriteHeader(status)
			w.Write([]byte(`{"type":"error","error":{"type":"api_error","message":"scripted failure"}}`))
			return
		}
		if i >= len(f.script) {
			i = len(f.script) - 1 // repeat the final response if over-called
		}
		json.NewEncoder(w).Encode(f.script[i])
	}))
	t.Cleanup(f.srv.Close)
	return f
}

// TestBotEngineScheduledTask drives the whole stage-2 loop: a schedule rule
// fires a task; the model asks for a fetch; the sidecar fetches the (loopback)
// feed under the allowlist and returns it as a tool_result; the model's final
// text is posted into the DM with the rule's notice riding along.
func TestBotEngineScheduledTask(t *testing.T) {
	t.Setenv("LCHAT_BOT_ALLOW_PRIVATE_FETCH", "1") // loopback feed + allow entries

	feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`<rss><item><title>Budget talks resume</title></item></rss>`))
	}))
	defer feed.Close()
	feedURL := feed.URL + "/feed.xml"

	// Call 1: fetch the feed (with a THINKING block, as live models send under
	// adaptive thinking — the loop must echo it back intact or the API 400s).
	// Call 2: attach a BAD card (must bounce with a validation error the model
	// can read) and a good one. Call 3: final text.
	claude := newScriptedAnthropic(t,
		map[string]any{"content": []map[string]any{
			{"type": "thinking", "thinking": "the member wants a digest; fetch first", "signature": "sig_abc123"},
			{"type": "tool_use", "id": "tu_1", "name": "fetch", "input": map[string]any{"url": feedURL}},
		}, "stop_reason": "tool_use"},
		map[string]any{"content": []map[string]any{
			{"type": "tool_use", "id": "tu_2", "name": "card", "input": map[string]any{"card": map[string]any{
				"schema": 1, "blocks": []map[string]any{{"b": "hologram"}}}}},
			{"type": "tool_use", "id": "tu_3", "name": "card", "input": map[string]any{"card": map[string]any{
				"schema": 1, "blocks": []map[string]any{
					{"b": "heading", "text": "Morning news"},
					{"b": "item", "text": "Budget talks resume", "source": "RTÉ"},
				}}}},
		}, "stop_reason": "tool_use"},
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Morning! One story today: budget talks resume."},
		}, "stop_reason": "end_turn"},
	)
	t.Setenv("ANTHROPIC_BASE_URL", claude.srv.URL)

	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	dawn := provisionNamed(t, ts.URL, "Dawn", true)
	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, dawn)

	dir := t.TempDir()
	sessionPath := dir + "/dawn.session.json"
	if err := dawn.Save(sessionPath); err != nil {
		t.Fatal(err)
	}
	recipe := map[string]any{"rules": []map[string]any{{
		"on": "schedule", "every": "1s", "action": "task",
		"task": map[string]any{
			"prompt": "Fetch the feed and post a one-line summary.",
			"tools":  []string{"fetch"},
			"fetch":  map[string]any{"allow": []string{feed.URL}},
			"post": map[string]any{"to": "dms", "card": true,
				"notice": map[string]any{"title": "🌅 Morning news", "body": "Your summary is ready"}},
		},
	}}}
	raw, _ := json.Marshal(recipe)
	if err := os.WriteFile(bot.RecipePathFor(sessionPath), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, err := bot.LoadRecipe(bot.RecipePathFor(sessionPath))
	if err != nil {
		t.Fatal(err)
	}

	ready := make(chan struct{})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	eng := &bot.Engine{Base: ts.URL, Session: dawn, SessionPath: sessionPath, Recipe: loaded,
		AIKey: "test-key", Ready: func() { close(ready) }, Logf: t.Logf}
	go eng.Run(ctx)
	awaitReady(t, ready)

	waitFor(t, "task result in the DM", func() bool {
		s.sweepDueScheduled()
		return len(botReplies(t, s, dmID, dmKey, "Dawn")) > 0
	})
	replies := botReplies(t, s, dmID, dmKey, "Dawn")
	if replies[0].Text != "Morning! One story today: budget talks resume." {
		t.Fatalf("bad task result: %+v", replies[0])
	}

	// The loop really round-tripped: request 2 carried a tool_result whose
	// content is the fetched feed body, and request 3 carried the card
	// validation bounce ("card invalid") plus the acceptance.
	claude.mu.Lock()
	defer claude.mu.Unlock()
	if len(claude.requests) < 3 {
		t.Fatalf("expected 3 model calls, got %d", len(claude.requests))
	}
	second, _ := json.Marshal(claude.requests[1]["messages"])
	if !strings.Contains(string(second), "tool_result") || !strings.Contains(string(second), "Budget talks resume") {
		t.Fatalf("second call missing the fetched tool_result: %s", second)
	}
	// The echoed assistant turn must carry the thinking block VERBATIM —
	// payload and signature — or live thinking+tools runs 400 (the bug a
	// member's real dry run surfaced; fakes without thinking blocks hid it).
	if !strings.Contains(string(second), `"thinking":"the member wants a digest; fetch first"`) ||
		!strings.Contains(string(second), `"signature":"sig_abc123"`) {
		t.Fatalf("second call dropped the thinking block payload: %s", second)
	}
	third, _ := json.Marshal(claude.requests[2]["messages"])
	if !strings.Contains(string(third), "card invalid") || !strings.Contains(string(third), "card attached") {
		t.Fatalf("third call missing the card bounce + acceptance: %s", third)
	}
	// A task run must badge the bot AI (usesModel counts task rules).
	uid, _ := s.db.deviceTokenUser(dawn.Token)
	var kind string
	s.db.sql.QueryRow("SELECT COALESCE(kind, '') FROM bot_configs WHERE user_id = ?", uid).Scan(&kind)
	if kind != "ai" {
		t.Fatalf("task bot should badge ai, got %q", kind)
	}

	// The notice and the (valid) card rode inside the ciphertext: decrypt the
	// posted payload and check directly (botReplies only surfaces text/actions).
	msgs, _ := s.db.messagesAfter(dmID, 0, 50)
	found := false
	for _, m := range msgs {
		var p struct {
			Name   string `json:"name"`
			Notice *struct {
				Title string `json:"title"`
			} `json:"notice"`
			Card *struct {
				Schema int              `json:"schema"`
				Blocks []map[string]any `json:"blocks"`
			} `json:"card"`
		}
		if e2ee.DecryptJSON(dmKey, m.Blob, &p) == nil && p.Name == "Dawn" &&
			p.Notice != nil && p.Notice.Title == "🌅 Morning news" &&
			p.Card != nil && p.Card.Schema == 1 && len(p.Card.Blocks) == 2 &&
			p.Card.Blocks[0]["text"] == "Morning news" {
			found = true
		}
	}
	if !found {
		t.Fatal("posted result did not carry the notice + the validated card")
	}
}
