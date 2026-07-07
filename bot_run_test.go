package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// provisionNamed provisions an identity whose roster label matches its payload
// name — how real members and bots look. (provisionTestBot's shared "TestBot"
// label would defeat the agent-skip rule these tests pin.)
func provisionNamed(t *testing.T, tsURL, name string, agent bool) *bot.Session {
	t.Helper()
	secret := mintInviteForTest(t, tsURL, name, agent)
	sess, err := bot.Provision(tsURL, secret, name)
	if err != nil {
		t.Fatalf("provision %s: %v", name, err)
	}
	return sess
}

// createThreadKind is createGroupWith for an arbitrary thread kind ("dm" for
// the bot-DM tests below).
func createThreadKind(t *testing.T, tsURL string, s *Server, kind string, sessions ...*bot.Session) (string, []byte) {
	t.Helper()
	threadKey, err := e2ee.GenerateKey()
	if err != nil {
		t.Fatal(err)
	}
	members := []map[string]string{}
	for _, sess := range sessions {
		uid, _ := s.db.deviceTokenUser(sess.Token)
		wrapped, err := e2ee.WrapThreadKey(e2ee.B64uEncode(threadKey), sess.UserPub)
		if err != nil {
			t.Fatal(err)
		}
		members = append(members, map[string]string{"user_id": uid, "wrapped": wrapped})
	}
	body, _ := json.Marshal(map[string]any{"token": sessions[0].Token, "kind": kind, "members": members})
	resp, err := http.Post(tsURL+"/api/threads", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out struct {
		ThreadID string `json:"thread_id"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil || out.ThreadID == "" {
		t.Fatalf("create %s thread: status %d err %v", kind, resp.StatusCode, err)
	}
	return out.ThreadID, threadKey
}

// postAs encrypts a plain chat payload under the thread key and posts it over
// the REST doorway (stores + broadcasts, same path as a WS "msg" frame).
func postAs(t *testing.T, tsURL string, sess *bot.Session, threadID string, threadKey []byte, text string) {
	t.Helper()
	blob, err := e2ee.EncryptJSON(threadKey, map[string]any{"name": sess.Name, "text": text, "ts": time.Now().UnixMilli()})
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]string{"thread_id": threadID, "blob": blob})
	resp, err := http.Post(tsURL+"/api/messages?token="+sess.Token, "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("post message: %d", resp.StatusCode)
	}
}

// botReplies returns the decrypted payloads authored by `name` in a thread.
func botReplies(t *testing.T, s *Server, threadID string, threadKey []byte, name string) []struct {
	Text    string
	Actions []map[string]any
} {
	t.Helper()
	msgs, err := s.db.messagesAfter(threadID, 0, 200)
	if err != nil {
		t.Fatal(err)
	}
	var out []struct {
		Text    string
		Actions []map[string]any
	}
	for _, m := range msgs {
		var p struct {
			Name    string           `json:"name"`
			Text    string           `json:"text"`
			Actions []map[string]any `json:"actions"`
		}
		if e2ee.DecryptJSON(threadKey, m.Blob, &p) != nil || p.Name != name {
			continue
		}
		out = append(out, struct {
			Text    string
			Actions []map[string]any
		}{p.Text, p.Actions})
	}
	return out
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

// TestBotRunCommandFloor drives the live runtime end-to-end against the real
// router: a provisioned bot connects over WebSocket, and the deterministic
// command floor answers a group @mention and a DM — with the non-mention group
// message provably ignored (replies are processed in order, so one reply after
// two posts means the first was skipped, no sleep needed).
func TestBotRunCommandFloor(t *testing.T) {
	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	groupID, groupKey := createGroupWith(t, ts.URL, s, owner, eleven)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rt := &bot.Runtime{Base: ts.URL, Session: eleven, Handler: bot.CommandFloor("Eleven", false), Logf: t.Logf}
	go rt.Run(ctx)

	// declareKind runs during connect setup, so the stored kind doubles as
	// "the bot is connected and listening".
	uid, _ := s.db.deviceTokenUser(eleven.Token)
	waitFor(t, "bot to connect", func() bool {
		var kind string
		s.db.sql.QueryRow("SELECT COALESCE(kind, '') FROM bot_configs WHERE user_id = ?", uid).Scan(&kind)
		return kind == "bot"
	})

	// A plain group message must not trigger the bot; the @mention after it must.
	postAs(t, ts.URL, owner, groupID, groupKey, "just chatting amongst ourselves")
	postAs(t, ts.URL, owner, groupID, groupKey, "@Eleven /theme lagoon")
	waitFor(t, "group reply", func() bool { return len(botReplies(t, s, groupID, groupKey, "Eleven")) > 0 })
	replies := botReplies(t, s, groupID, groupKey, "Eleven")
	if len(replies) != 1 {
		t.Fatalf("got %d replies, want 1 (the plain message must be ignored)", len(replies))
	}
	if !strings.Contains(replies[0].Text, "Lagoon") ||
		len(replies[0].Actions) != 1 || replies[0].Actions[0]["theme"] != "lagoon" {
		t.Fatalf("bad /theme reply: %+v", replies[0])
	}

	// A DM created while the bot is already connected exercises the
	// unknown-thread path — and its FIRST message must get a reply (the cursor
	// rewind in onFrame; the Node runtime drops this one).
	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, eleven)
	postAs(t, ts.URL, owner, dmID, dmKey, "hello there")
	waitFor(t, "dm reply", func() bool { return len(botReplies(t, s, dmID, dmKey, "Eleven")) > 0 })
	dmReplies := botReplies(t, s, dmID, dmKey, "Eleven")
	if !strings.Contains(dmReplies[0].Text, "/help") {
		t.Fatalf("dm to a no-AI bot should degrade to the commands hint: %+v", dmReplies[0])
	}

	// Bare command in the DM answers deterministically.
	postAs(t, ts.URL, owner, dmID, dmKey, "/help")
	waitFor(t, "help reply", func() bool { return len(botReplies(t, s, dmID, dmKey, "Eleven")) >= 2 })
	dmReplies = botReplies(t, s, dmID, dmKey, "Eleven")
	help := dmReplies[len(dmReplies)-1]
	if !strings.Contains(help.Text, "/theme") || !strings.Contains(help.Text, "aren't enabled") {
		t.Fatalf("bad /help reply: %+v", help)
	}
}

// TestBotRunIgnoresOtherAgents pins the bots-never-talk-to-bots rule: a message
// authored under another agent's roster label gets no reply, even in a DM.
func TestBotRunIgnoresOtherAgents(t *testing.T) {
	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	announcer := provisionNamed(t, ts.URL, "Announcer", true)
	// All three share the group: the ping-pong risk the rule prevents only
	// exists between bots in the same thread — which is also what puts the
	// Announcer in Eleven's (connections-only) roster.
	threadID, threadKey := createThreadKind(t, ts.URL, s, "group", owner, eleven, announcer)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rt := &bot.Runtime{Base: ts.URL, Session: eleven, Handler: bot.CommandFloor("Eleven", false), Logf: t.Logf}
	go rt.Run(ctx)

	uid, _ := s.db.deviceTokenUser(eleven.Token)
	waitFor(t, "bot to connect", func() bool {
		var kind string
		s.db.sql.QueryRow("SELECT COALESCE(kind, '') FROM bot_configs WHERE user_id = ?", uid).Scan(&kind)
		return kind == "bot"
	})

	// An agent-authored mention must be skipped; prove it with an ordinary
	// mention after it that gets the (single) reply.
	postAs(t, ts.URL, announcer, threadID, threadKey, "@Eleven /help")
	postAs(t, ts.URL, owner, threadID, threadKey, "@Eleven /light")
	waitFor(t, "reply", func() bool { return len(botReplies(t, s, threadID, threadKey, "Eleven")) > 0 })
	replies := botReplies(t, s, threadID, threadKey, "Eleven")
	if len(replies) != 1 || replies[0].Actions[0]["appearance"] != "light" {
		t.Fatalf("agent-authored mention must be ignored; got %+v", replies)
	}
}

// TestBotEngineRecipe drives a recipe end-to-end: a watcher rule nudges on a
// keyword in an unaddressed group message, the commands rule still answers
// mentions, and a changelog rule announces fresh entries — one Engine, one
// identity, all three behaviours live.
func TestBotEngineRecipe(t *testing.T) {
	ts, s := newTestServer(t)
	if len(s.changelog) < 1 {
		t.Fatal("embedded changelog is empty")
	}
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	groupID, groupKey := createGroupWith(t, ts.URL, s, owner, eleven)

	dir := t.TempDir()
	sessionPath := dir + "/eleven.session.json"
	if err := eleven.Save(sessionPath); err != nil {
		t.Fatal(err)
	}
	recipeSrc := `{"rules":[
		{"on":"message","match":"any","regex":"(?i)\\bguys\\b","action":"reply","text":"Hey {name} — how about \"folks\"?"},
		{"on":"message","action":"commands"},
		{"on":"changelog","action":"announce","every":"50ms"}
	]}`
	if err := os.WriteFile(bot.RecipePathFor(sessionPath), []byte(recipeSrc), 0o600); err != nil {
		t.Fatal(err)
	}
	recipe, err := bot.LoadRecipe(bot.RecipePathFor(sessionPath))
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	eng := &bot.Engine{Base: ts.URL, Session: eleven, SessionPath: sessionPath, Recipe: recipe, Logf: t.Logf}
	go eng.Run(ctx)

	// The changelog poller baselines silently on its first tick.
	statePath := bot.StatePathFor(sessionPath)
	waitFor(t, "announce baseline", func() bool { _, err := os.Stat(statePath); return err == nil })

	uid, _ := s.db.deviceTokenUser(eleven.Token)
	waitFor(t, "bot to connect", func() bool {
		var kind string
		s.db.sql.QueryRow("SELECT COALESCE(kind, '') FROM bot_configs WHERE user_id = ?", uid).Scan(&kind)
		return kind == "bot"
	})

	// Unaddressed keyword → the watcher's templated nudge.
	postAs(t, ts.URL, owner, groupID, groupKey, "morning guys")
	waitFor(t, "nudge", func() bool { return len(botReplies(t, s, groupID, groupKey, "Eleven")) > 0 })
	replies := botReplies(t, s, groupID, groupKey, "Eleven")
	if replies[0].Text != "Hey Owner — how about \"folks\"?" {
		t.Fatalf("bad nudge: %+v", replies[0])
	}

	// Mentioned command still reaches the floor through the recipe.
	postAs(t, ts.URL, owner, groupID, groupKey, "@Eleven /dark")
	waitFor(t, "command reply", func() bool { return len(botReplies(t, s, groupID, groupKey, "Eleven")) >= 2 })
	replies = botReplies(t, s, groupID, groupKey, "Eleven")
	if replies[1].Actions[0]["appearance"] != "dark" {
		t.Fatalf("bad command reply: %+v", replies[1])
	}

	// Forget the newest changelog entry → the poller announces it within a tick.
	raw, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatal(err)
	}
	var state struct {
		Announced []string `json:"announced"`
	}
	if err := json.Unmarshal(raw, &state); err != nil {
		t.Fatal(err)
	}
	state.Announced = state.Announced[:len(state.Announced)-1]
	raw, _ = json.Marshal(state)
	if err := os.WriteFile(statePath, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "announcement", func() bool {
		for _, r := range botReplies(t, s, groupID, groupKey, "Eleven") {
			if strings.Contains(r.Text, "🚀 Just shipped:") {
				return true
			}
		}
		return false
	})
}
