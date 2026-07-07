package main

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// postTypedAs posts a typed protocol event (builder.approve, charter.set) as
// a member — what the web consent-chip runner does on a tap.
func postTypedAs(t *testing.T, tsURL string, sess *bot.Session, threadID string, key []byte, event map[string]any) {
	t.Helper()
	payload := map[string]any{"name": sess.Name, "ts": time.Now().UnixMilli()}
	for k, v := range event {
		payload[k] = v
	}
	blob, err := e2ee.EncryptJSON(key, payload)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]any{"thread_id": threadID, "blob": blob})
	resp, err := http.Post(tsURL+"/api/messages?token="+sess.Token, "application/json", strings.NewReader(string(body)))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("post typed event: %d", resp.StatusCode)
	}
}

// TestMemberBotEndToEnd is the whole stage-5 walkthrough against the real
// router: Owner asks Eleven for a bot → Eleven (scripted model) proposes a
// create_bot consent chip → the Owner's tap posts builder.approve → the
// factory mints Dawn (POST /api/agents), Dawn creates her own E2EE DM with
// the Owner, records her charter (silent charter.set), says hello, and her
// engine comes up under the supervisor — whose schedule then fires her task.
// Finally the Owner revises the charter in Dawn's DM and Dawn confirms,
// persists, and restarts onto the new spec.
func TestMemberBotEndToEnd(t *testing.T) {
	claude := newScriptedAnthropic(t,
		// Eleven's builder proposal, then Dawn's task runs (the last response
		// repeats for every subsequent model call).
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Here's the plan — tap to create her."},
			{"type": "tool_use", "id": "tu_1", "name": "create_bot", "input": map[string]any{
				"name": "Dawn", "glyph": "🌅",
				"persona":     "You are Dawn, a concise morning assistant.",
				"every":       "1s",
				"task_prompt": "Post a cheerful one-line good morning.",
			}},
		}, "stop_reason": "tool_use"},
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Good morning! ☀️"},
		}, "stop_reason": "end_turn"},
	)
	t.Setenv("ANTHROPIC_BASE_URL", claude.srv.URL)

	ts, s := newTestServer(t)
	enableMemberBots(t, ts.URL)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	vetAgent(t, s, eleven.Token)
	ownerID, _ := s.db.deviceTokenUser(owner.Token)

	// The supervisor runs the fleet from a directory: Eleven's session goes
	// in; Dawn's will be dropped there by the factory.
	dir := t.TempDir()
	if err := eleven.Save(filepath.Join(dir, "eleven.session.json")); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	readyNames := map[string]int{}
	sv := &bot.Supervisor{Base: ts.URL, Dir: dir, AIKey: "test-key", Logf: t.Logf,
		Ready: func(name string) {
			mu.Lock()
			readyNames[name]++
			mu.Unlock()
		}}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go sv.Run(ctx)
	waitFor(t, "eleven ready", func() bool {
		mu.Lock()
		defer mu.Unlock()
		return readyNames["Eleven"] > 0
	})

	// Owner asks; Eleven's (scripted) brain proposes the consent chip.
	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, eleven)
	postAs(t, ts.URL, owner, dmID, dmKey, "Make me a bot that says good morning every day")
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
	if chip["bot"] != "Dawn" || chip["glyph"] != "🌅" {
		t.Fatalf("bad consent chip: %+v", chip)
	}
	spec, _ := chip["spec"].(map[string]any)
	if spec == nil || spec["task_prompt"] == "" {
		t.Fatalf("chip carries no spec: %+v", chip)
	}

	// The tap: post builder.approve with the chip's draft.
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "builder.approve", "bot": chip["bot"], "glyph": chip["glyph"], "spec": spec,
	})

	// Dawn exists, owned by the Owner, and Eleven announced her.
	var dawnID string
	waitFor(t, "Dawn minted", func() bool {
		s.db.sql.QueryRow("SELECT id FROM users WHERE label = 'Dawn' AND created_for = ?", ownerID).Scan(&dawnID)
		return dawnID != ""
	})
	waitFor(t, "Eleven's announcement", func() bool {
		for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
			if strings.Contains(r.Text, "Meet Dawn") {
				return true
			}
		}
		return false
	})

	// Dawn created a real E2EE DM with the Owner: unwrap the Owner's copy of
	// its key and read the hello + the charter record.
	var dawnDM string
	err := s.db.sql.QueryRow(`
		SELECT m1.thread_id FROM thread_members m1
		JOIN thread_members m2 ON m2.thread_id = m1.thread_id AND m2.user_id = ?
		JOIN threads t ON t.id = m1.thread_id AND t.kind = 'dm'
		WHERE m1.user_id = ?`, ownerID, dawnID).Scan(&dawnDM)
	if err != nil {
		t.Fatalf("Dawn↔Owner DM: %v", err)
	}
	wrapped, found, err := s.db.wrappedKeyFor(dawnDM, ownerID)
	if err != nil || !found {
		t.Fatalf("owner's wrapped key: found=%v err=%v", found, err)
	}
	keyB64, err := e2ee.UnwrapThreadKey(wrapped, owner.UserPriv)
	if err != nil {
		t.Fatalf("unwrap (the key must be wrapped to the OWNER's pubkey): %v", err)
	}
	dawnKey, _ := e2ee.ImportKey(keyB64)

	waitFor(t, "Dawn's hello", func() bool {
		for _, r := range botReplies(t, s, dawnDM, dawnKey, "Dawn") {
			if strings.Contains(r.Text, "I'm Dawn") {
				return true
			}
		}
		return false
	})
	msgs, _ := s.db.messagesAfter(dawnDM, 0, 50)
	charterSeen := false
	for _, m := range msgs {
		var p struct {
			Type string `json:"type"`
			Bot  string `json:"name"`
		}
		if e2ee.DecryptJSON(dawnKey, m.Blob, &p) == nil && p.Type == "charter.set" {
			charterSeen = true
		}
	}
	if !charterSeen {
		t.Fatal("the charter.set record is missing from Dawn's DM")
	}

	// Dawn's engine is up (the factory adopted her) and her schedule fires:
	// the task posts the scripted model text into the DM.
	waitFor(t, "Dawn ready", func() bool {
		mu.Lock()
		defer mu.Unlock()
		return readyNames["Dawn"] > 0
	})
	waitFor(t, "Dawn's scheduled task result", func() bool {
		s.sweepDueScheduled()
		for _, r := range botReplies(t, s, dawnDM, dawnKey, "Dawn") {
			if strings.Contains(r.Text, "Good morning! ☀️") {
				return true
			}
		}
		return false
	})

	// Session + charter live in the fleet directory.
	if _, err := os.Stat(filepath.Join(dir, "dawn.session.json")); err != nil {
		t.Fatalf("dawn session file: %v", err)
	}
	charterPath := bot.CharterPathFor(filepath.Join(dir, "dawn.session.json"))
	raw, err := os.ReadFile(charterPath)
	if err != nil || !strings.Contains(string(raw), "cheerful one-line") {
		t.Fatalf("charter file: %v %s", err, raw)
	}

	// The edit: an invalid revision bounces with a voice; a valid one is
	// confirmed, persisted, and restarts Dawn onto the new spec.
	postTypedAs(t, ts.URL, owner, dawnDM, dawnKey, map[string]any{
		"type": "charter.set", "spec": map[string]any{"task_prompt": "x", "at": "25:00"},
	})
	waitFor(t, "invalid revision bounced", func() bool {
		for _, r := range botReplies(t, s, dawnDM, dawnKey, "Dawn") {
			if strings.Contains(r.Text, "doesn't validate") {
				return true
			}
		}
		return false
	})
	postTypedAs(t, ts.URL, owner, dawnDM, dawnKey, map[string]any{
		"type": "charter.set", "spec": map[string]any{
			"persona": "You are Dawn.", "every": "1s",
			"task_prompt": "Post a VERY cheerful two-line good morning.",
		},
	})
	waitFor(t, "revision confirmed", func() bool {
		for _, r := range botReplies(t, s, dawnDM, dawnKey, "Dawn") {
			if strings.Contains(r.Text, "Done — from now on") {
				return true
			}
		}
		return false
	})
	waitFor(t, "charter file updated", func() bool {
		raw, _ := os.ReadFile(charterPath)
		return strings.Contains(string(raw), "VERY cheerful")
	})
	waitFor(t, "Dawn restarted onto the new spec", func() bool {
		mu.Lock()
		defer mu.Unlock()
		return readyNames["Dawn"] > 1
	})
}
