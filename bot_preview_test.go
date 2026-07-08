package main

import (
	"context"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// TestBuilderPreview drives the collaborative design loop: Eleven proposes a
// draft → the draft is DRY-RUN (a real task execution, nothing posted) → a
// builder.draft event carries the design + sample output to the drafting-
// table panel → the consent chip still rides the reply → approval creates the
// bot, the Meet message reads as the human description (never the task
// prompt), and builder.done folds the table away.
func TestBuilderPreview(t *testing.T) {
	claude := newScriptedAnthropic(t,
		// [0] Eleven's proposal: text + the create_bot draft (with description).
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Here's the design — see the preview beside this chat."},
			{"type": "tool_use", "id": "tu_1", "name": "create_bot", "input": map[string]any{
				"name": "Dawn", "glyph": "🌅",
				"description": "Your morning news digest",
				"every":       "1s",
				"task_prompt": "Fetch the latest items and write a 6-10 item summary grouped by theme.",
			}},
		}, "stop_reason": "tool_use"},
		// [1] The dry run's model call — the sample the panel shows.
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "SAMPLE DIGEST: budget talks resume; airport ruling Thursday."},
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
	ready := map[string]int{}
	sv := &bot.Supervisor{Base: ts.URL, Dir: dir, AIKey: "test-key", Logf: t.Logf,
		Ready: func(name string) { mu.Lock(); ready[name]++; mu.Unlock() }}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go sv.Run(ctx)
	waitFor(t, "eleven ready", func() bool { mu.Lock(); defer mu.Unlock(); return ready["Eleven"] > 0 })

	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, eleven)
	postAs(t, ts.URL, owner, dmID, dmKey, "Make me a morning news bot")

	// The drafting table gets the design + the dry run's sample BEFORE (or
	// with) the reply; the reply still carries the consent chip.
	type draftEvt struct {
		Type    string         `json:"type"`
		Bot     string         `json:"bot"`
		Summary string         `json:"summary"`
		Sample  map[string]any `json:"sample"`
	}
	var draft *draftEvt
	waitFor(t, "builder.draft on the table", func() bool {
		msgs, _ := s.db.messagesAfter(dmID, 0, 100)
		for _, m := range msgs {
			var d draftEvt
			if e2ee.DecryptJSON(dmKey, m.Blob, &d) == nil && d.Type == "builder.draft" {
				draft = &d
			}
		}
		return draft != nil
	})
	if draft.Bot != "Dawn" || !strings.Contains(draft.Summary, "Your morning news digest") {
		t.Fatalf("draft: %+v", draft)
	}
	if txt, _ := draft.Sample["text"].(string); !strings.Contains(txt, "SAMPLE DIGEST") {
		t.Fatalf("draft sample must carry the dry run's output: %+v", draft.Sample)
	}
	// The summary is the human line — the task prompt must NOT leak into it.
	if strings.Contains(draft.Summary, "Fetch the latest items") {
		t.Fatalf("summary leaks the task prompt: %q", draft.Summary)
	}

	waitFor(t, "consent chip", func() bool {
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

	// Approve. The Meet message reads as the description; the table folds away.
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "builder.approve", "bot": chip["bot"], "glyph": chip["glyph"], "spec": chip["spec"],
	})
	waitFor(t, "Meet message", func() bool {
		for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
			if strings.Contains(r.Text, "Meet Dawn") {
				if strings.Contains(r.Text, "Fetch the latest items") {
					t.Fatalf("Meet message leaks the task prompt: %q", r.Text)
				}
				return strings.Contains(r.Text, "Your morning news digest")
			}
		}
		return false
	})
	waitFor(t, "builder.done folds the table", func() bool {
		msgs, _ := s.db.messagesAfter(dmID, 0, 200)
		for _, m := range msgs {
			var d struct {
				Type string `json:"type"`
			}
			if e2ee.DecryptJSON(dmKey, m.Blob, &d) == nil && d.Type == "builder.done" {
				return true
			}
		}
		return false
	})
}

// TestBuilderPreviewFailureHoldsChip: the dry run is a GATE — a draft whose
// test run failed gets NO Create button; the reply asks to fix the design and
// the drafting table carries the failure detail.
func TestBuilderPreviewFailureHoldsChip(t *testing.T) {
	claude := newScriptedAnthropic(t,
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Here's the design."},
			{"type": "tool_use", "id": "tu_1", "name": "create_bot", "input": map[string]any{
				"name": "Dawn", "glyph": "🌅", "description": "Your morning digest",
				"every": "1s", "task_prompt": "Summarise the morning.",
			}},
		}, "stop_reason": "tool_use"},
	)
	claude.mu.Lock()
	claude.failAt = map[int]int{1: 500} // the dry run's model call dies
	claude.mu.Unlock()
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
	postAs(t, ts.URL, owner, dmID, dmKey, "Make me a morning bot")

	waitFor(t, "held-chip reply", func() bool {
		for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
			if strings.Contains(r.Text, "holding the Create button") {
				if len(r.Actions) != 0 {
					t.Fatalf("failed dry run must strip the chip: %+v", r.Actions)
				}
				return true
			}
		}
		return false
	})
	// The drafting table still shows the design WITH its failure detail.
	found := false
	msgs, _ := s.db.messagesAfter(dmID, 0, 100)
	for _, m := range msgs {
		var d struct {
			Type        string `json:"type"`
			SampleError string `json:"sample_error"`
		}
		if e2ee.DecryptJSON(dmKey, m.Blob, &d) == nil && d.Type == "builder.draft" && d.SampleError != "" {
			found = true
		}
	}
	if !found {
		t.Fatal("builder.draft must carry sample_error for the panel")
	}
}
