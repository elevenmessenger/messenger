package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// TestBotEngineScheduleRule drives a schedule rule end-to-end: the engine arms
// a server-side alarm in the bot's own self-thread, the sweep delivers the
// encrypted bot.tick, and the rule's reply lands in the DM — then the alarm is
// re-armed for the next interval. The server never saw anything but ciphertext
// and (thread, time).
func TestBotEngineScheduleRule(t *testing.T) {
	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	dawn := provisionNamed(t, ts.URL, "Dawn", true)
	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, dawn)

	dir := t.TempDir()
	sessionPath := dir + "/dawn.session.json"
	if err := dawn.Save(sessionPath); err != nil {
		t.Fatal(err)
	}
	recipeSrc := `{"rules":[
		{"on":"schedule","every":"1s","action":"reply","text":"tick!"},
		{"on":"message","action":"commands"}
	]}`
	if err := os.WriteFile(bot.RecipePathFor(sessionPath), []byte(recipeSrc), 0o600); err != nil {
		t.Fatal(err)
	}
	recipe, err := bot.LoadRecipe(bot.RecipePathFor(sessionPath))
	if err != nil {
		t.Fatal(err)
	}

	ready := make(chan struct{})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	eng := &bot.Engine{Base: ts.URL, Session: dawn, SessionPath: sessionPath, Recipe: recipe,
		Ready: func() { close(ready) }, Logf: t.Logf}
	go eng.Run(ctx)
	awaitReady(t, ready)

	// Ready implies armed: the bot created a self-thread (its private
	// workspace) holding exactly one pending alarm.
	uid, _ := s.db.deviceTokenUser(dawn.Token)
	var selfID string
	err = s.db.sql.QueryRow(
		`SELECT t.id FROM threads t JOIN thread_members m ON m.thread_id = t.id
		 WHERE t.kind = 'self' AND m.user_id = ?`, uid).Scan(&selfID)
	if err != nil {
		t.Fatalf("bot self-thread: %v", err)
	}
	if n := s.db.countScheduledMessages(selfID); n != 1 {
		t.Fatalf("want 1 pending alarm after connect, got %d", n)
	}

	// The sweep delivers the due tick; the rule posts into the DM.
	waitFor(t, "scheduled reply", func() bool {
		s.sweepDueScheduled()
		return len(botReplies(t, s, dmID, dmKey, "Dawn")) > 0
	})
	if replies := botReplies(t, s, dmID, dmKey, "Dawn"); replies[0].Text != "tick!" {
		t.Fatalf("bad scheduled reply: %+v", replies[0])
	}

	// Firing re-arms: a fresh pending alarm exists for the next occurrence.
	waitFor(t, "re-armed alarm", func() bool {
		return s.db.countScheduledMessages(selfID) == 1
	})
}

// TestPostMessageSilent pins the silent flag: the message is stored and
// returned like any other, and the flag is envelope metadata the server
// honours by skipping push (the store/broadcast path is shared, so storage
// proves the route; push has no observable side effect in tests).
func TestPostMessageSilent(t *testing.T) {
	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	other := provisionNamed(t, ts.URL, "Other", false)
	threadID, threadKey := createThreadKind(t, ts.URL, s, "dm", owner, other)

	blob, err := e2ee.EncryptJSON(threadKey, map[string]any{"type": "charter.set", "name": "Owner", "v": 1})
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]any{"thread_id": threadID, "blob": blob, "silent": true})
	resp, err := http.Post(ts.URL+"/api/messages?token="+owner.Token, "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("silent post: %d", resp.StatusCode)
	}
	var m Message
	if err := json.NewDecoder(resp.Body).Decode(&m); err != nil || m.ID == 0 {
		t.Fatalf("silent post not stored: %v %+v", err, m)
	}
	msgs, err := s.db.messagesAfter(threadID, 0, 10)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("stored messages: %v (%d)", err, len(msgs))
	}
}
