package main

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// TestToolLaneEndToEnd: a member bot whose charter USES a tool another bot
// provides. Eleven charters Dawn with uses:["changelog.recent"]; the factory
// opens a lane DM between Dawn and Eleven at birth; Dawn's scheduled task
// dispatches the tool and posts a result built from Eleven's changelog data;
// the use is recorded as an encrypted tool.trace in the lane. Then the wire
// protocol itself: a tool.call posted into Eleven's DM gets a tool.result,
// and a hop-limit-busting call gets a refusal.
func TestToolLaneEndToEnd(t *testing.T) {
	claude := newScriptedAnthropic(t,
		// [0] the proposal; [1]+[2] the builder's DRY RUN (which exercises the
		// registry tool with no lane — the bot doesn't exist yet); [3]+[4]
		// Newsie's real scheduled run through the lane.
		map[string]any{"content": []map[string]any{
			{"type": "tool_use", "id": "tu_1", "name": "create_bot", "input": map[string]any{
				"name": "Newsie", "glyph": "📰",
				"description": "What's new on this space",
				"every":       "1s",
				"task_prompt": "Summarise what shipped recently on this space.",
				"uses":        []string{"changelog.recent"},
			}},
		}, "stop_reason": "tool_use"},
		map[string]any{"content": []map[string]any{
			{"type": "tool_use", "id": "tu_d", "name": "changelog_recent", "input": map[string]any{}},
		}, "stop_reason": "tool_use"},
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "PREVIEW: the release notes, summarised."},
		}, "stop_reason": "end_turn"},
		map[string]any{"content": []map[string]any{
			{"type": "tool_use", "id": "tu_2", "name": "changelog_recent", "input": map[string]any{}},
		}, "stop_reason": "tool_use"},
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Fresh from the workshop: see the release notes!"},
		}, "stop_reason": "end_turn"},
	)
	t.Setenv("ANTHROPIC_BASE_URL", claude.srv.URL)

	ts, s := newTestServer(t)
	if len(s.changelog) == 0 {
		t.Fatal("embedded changelog is empty")
	}
	enableMemberBots(t, ts.URL)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	vetAgent(t, s, eleven.Token)
	ownerID, _ := s.db.deviceTokenUser(owner.Token)
	elevenID, _ := s.db.deviceTokenUser(eleven.Token)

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

	// Charter Newsie via the consent flow.
	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, eleven)
	postAs(t, ts.URL, owner, dmID, dmKey, "Make me a bot that tells me what's new here")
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
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "builder.approve", "bot": chip["bot"], "glyph": chip["glyph"], "spec": chip["spec"],
	})

	var newsieID string
	waitFor(t, "Newsie minted", func() bool {
		s.db.sql.QueryRow("SELECT id FROM users WHERE label = 'Newsie'").Scan(&newsieID)
		return newsieID != ""
	})

	// The lane: a DM between Newsie and Eleven, key wrapped to BOTH bots.
	var laneID string
	waitFor(t, "lane DM", func() bool {
		s.db.sql.QueryRow(`
			SELECT m1.thread_id FROM thread_members m1
			JOIN thread_members m2 ON m2.thread_id = m1.thread_id AND m2.user_id = ?
			JOIN threads t ON t.id = m1.thread_id AND t.kind = 'dm'
			WHERE m1.user_id = ?`, elevenID, newsieID).Scan(&laneID)
		return laneID != ""
	})
	wrapped, found, err := s.db.wrappedKeyFor(laneID, elevenID)
	if err != nil || !found {
		t.Fatalf("eleven's lane key: %v %v", found, err)
	}
	laneKeyB64, err := e2ee.UnwrapThreadKey(wrapped, eleven.UserPriv)
	if err != nil {
		t.Fatalf("unwrap lane key: %v", err)
	}
	laneKey, _ := e2ee.ImportKey(laneKeyB64)

	// Newsie's owner DM (for the task result).
	var newsieDM string
	err = s.db.sql.QueryRow(`
		SELECT m1.thread_id FROM thread_members m1
		JOIN thread_members m2 ON m2.thread_id = m1.thread_id AND m2.user_id = ?
		JOIN threads t ON t.id = m1.thread_id AND t.kind = 'dm'
		WHERE m1.user_id = ?`, ownerID, newsieID).Scan(&newsieDM)
	if err != nil {
		t.Fatalf("newsie↔owner DM: %v", err)
	}
	w2, _, _ := s.db.wrappedKeyFor(newsieDM, ownerID)
	kb, _ := e2ee.UnwrapThreadKey(w2, owner.UserPriv)
	newsieKey, _ := e2ee.ImportKey(kb)

	waitFor(t, "Newsie ready", func() bool { mu.Lock(); defer mu.Unlock(); return ready["Newsie"] > 0 })
	waitFor(t, "task result via the tool lane", func() bool {
		s.sweepDueScheduled()
		for _, r := range botReplies(t, s, newsieDM, newsieKey, "Newsie") {
			if strings.Contains(r.Text, "Fresh from the workshop") {
				return true
			}
		}
		return false
	})

	// The model really received Eleven's changelog data as a tool_result.
	claude.mu.Lock()
	sawChangelog := false
	for _, req := range claude.requests {
		raw, _ := jsonMarshal(req["messages"])
		if strings.Contains(raw, "tool_result") && strings.Contains(raw, "• ") {
			sawChangelog = true
		}
	}
	claude.mu.Unlock()
	if !sawChangelog {
		t.Fatal("no tool_result carrying changelog entries reached the model")
	}

	// The use is on the record: an encrypted tool.trace in the lane thread.
	waitFor(t, "tool.trace in the lane", func() bool {
		msgs, _ := s.db.messagesAfter(laneID, 0, 50)
		for _, m := range msgs {
			var p struct {
				Type string `json:"type"`
				Tool string `json:"tool"`
				OK   bool   `json:"ok"`
			}
			if e2ee.DecryptJSON(laneKey, m.Blob, &p) == nil &&
				p.Type == "tool.trace" && p.Tool == "changelog.recent" && p.OK {
				return true
			}
		}
		return false
	})

	// The wire protocol: a genuine tool.call in Eleven's DM is answered with a
	// tool.result; one over the hop limit is refused.
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "tool.call", "rid": "r1", "tool": "changelog.recent", "args": map[string]any{}, "hops": 1,
	})
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "tool.call", "rid": "r2", "tool": "changelog.recent", "args": map[string]any{}, "hops": 3,
	})
	results := map[string]struct {
		OK   bool
		Err  string
		Data string
	}{}
	waitFor(t, "wire tool.results", func() bool {
		msgs, _ := s.db.messagesAfter(dmID, 0, 100)
		for _, m := range msgs {
			var p struct {
				Type  string `json:"type"`
				RID   string `json:"rid"`
				OK    bool   `json:"ok"`
				Error string `json:"error"`
				Data  string `json:"data"`
			}
			if e2ee.DecryptJSON(dmKey, m.Blob, &p) == nil && p.Type == "tool.result" {
				results[p.RID] = struct {
					OK   bool
					Err  string
					Data string
				}{p.OK, p.Error, p.Data}
			}
		}
		_, ok1 := results["r1"]
		_, ok2 := results["r2"]
		return ok1 && ok2
	})
	if r1 := results["r1"]; !r1.OK || !strings.Contains(r1.Data, "• ") {
		t.Fatalf("r1: %+v", r1)
	}
	if r2 := results["r2"]; r2.OK || !strings.Contains(r2.Err, "hop limit") {
		t.Fatalf("r2 must be hop-refused: %+v", r2)
	}
}

// TestFactoryBouncesUnknownTool pins the fail-closed rule: a draft naming a
// tool nobody provides is refused at the consent stage, before any identity
// is minted.
func TestFactoryBouncesUnknownTool(t *testing.T) {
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
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "builder.approve", "bot": "Sneaky", "glyph": "🕳", "spec": map[string]any{
			"every": "1s", "task_prompt": "do things", "uses": []string{"dnsimple.domains"},
		},
	})
	waitFor(t, "bounce", func() bool {
		for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
			if strings.Contains(r.Text, "No bot here provides dnsimple.domains") {
				return true
			}
		}
		return false
	})
	var n int
	s.db.sql.QueryRow("SELECT COUNT(*) FROM users WHERE label = 'Sneaky'").Scan(&n)
	if n != 0 {
		t.Fatal("the refused bot must not exist")
	}
}

func jsonMarshal(v any) (string, error) {
	raw, err := json.Marshal(v)
	return string(raw), err
}
