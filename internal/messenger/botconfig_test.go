package messenger

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/bot"
)

// 🤖 A sidecar reads its settings when it connects, so the space closes a bot's
// connection when what it's told has changed: that bot's, and nobody else's.
func TestChangedBotSettingsCloseItsConnection(t *testing.T) {
	const told = `{"system_prompt":"be brief","listen":"name","description":"Helps"}`
	for _, c := range []struct {
		name, path, body string
		bot, otherBot    bool // whose is closed
	}{
		{"told something else", "/api/admin/bots/{bot}/config", `{"system_prompt":"be kind","listen":"name","description":"Helps"}`, true, false},
		{"saved as it was", "/api/admin/bots/{bot}/config", told, false, false},
		{"only what members see", "/api/admin/bots/{bot}/config", `{"system_prompt":"be brief","listen":"name","description":"Helps a lot","available_to_members":true}`, false, false},
		{"refused", "/api/admin/bots/{bot}/config", `{"listen":"everything"}`, false, false},
		{"AI off", "/api/admin/settings", `{"ai_enabled":false}`, true, true},
		{"AI on, as it was", "/api/admin/settings", `{"ai_enabled":true}`, false, false},
		{"another setting", "/api/admin/settings", `{"bots_enabled":false}`, false, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			ts, s := newTestServer(t)
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			sunny, sunnyID, sunnyChat := joinedMember(t, s, "Sunny")
			moon, moonID, moonChat := joinedMember(t, s, "Moon")
			sam, _, samChat := joinedMember(t, s, "Sam")
			for _, id := range []string{sunnyID, moonID} {
				if err := s.db.setUserAgent(id); err != nil {
					t.Fatal(err)
				}
			}
			adminPost(t, ts.URL+"/api/admin/bots/"+sunnyID+"/config", told)
			a, b, person := dialWS(t, ctx, ts.URL, sunny, sunnyChat), dialWS(t, ctx, ts.URL, moon, moonChat), dialWS(t, ctx, ts.URL, sam, samChat)
			adminPost(t, ts.URL+strings.Replace(c.path, "{bot}", sunnyID, 1), c.body)
			if got := closed(a); got != c.bot {
				t.Errorf("the bot's connection closed: %v, want %v", got, c.bot)
			}
			if got := closed(b); got != c.otherBot {
				t.Errorf("the other bot's connection closed: %v, want %v", got, c.otherBot)
			}
			if closed(person) {
				t.Error("a person's connection was closed")
			}
		})
	}
}

// And a real one comes back by itself, with what it's been told since.
func TestBotUsesChangedSettingsAtOnce(t *testing.T) {
	var mu sync.Mutex
	var asked []string // the latest request to the model is the last
	model := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		asked = append(asked, string(b))
		mu.Unlock()
		json.NewEncoder(w).Encode(map[string]any{"content": []map[string]any{{"type": "text", "text": "Hello."}}, "stop_reason": "end_turn"})
	}))
	defer model.Close()
	t.Setenv("ANTHROPIC_BASE_URL", model.URL)
	calls := func() int { mu.Lock(); defer mu.Unlock(); return len(asked) }

	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	sunny := provisionNamed(t, ts.URL, "Sunny", true)
	ownerID, _ := s.db.deviceTokenUser(owner.Token)
	sunnyID, _ := s.db.deviceTokenUser(sunny.Token)
	chat, key := createThreadKind(t, ts.URL, s, "dm", owner, sunny)
	path := t.TempDir() + "/session.json"
	if err := sunny.Save(path); err != nil {
		t.Fatal(err)
	}
	ready := make(chan struct{}, 10)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	eng := &bot.Engine{Base: ts.URL, Session: sunny, SessionPath: path, Recipe: bot.DefaultRecipe(), AIKey: "test-key",
		Ready: func() { ready <- struct{}{} }, Logf: t.Logf}
	go eng.Run(ctx)
	back := func() {
		t.Helper()
		select {
		case <-ready:
		case <-time.After(10 * time.Second):
			t.Fatal("the bot didn't connect")
		}
	}
	back()

	postAsMember(t, ts.URL, chat, key, owner, ownerID, "Good morning")
	waitFor(t, "an answer", func() bool { return calls() == 1 && len(botReplies(t, s, chat, key, "Sunny")) == 1 })
	adminPost(t, ts.URL+"/api/admin/bots/"+sunnyID+"/config", `{"system_prompt":"Speak like a lighthouse keeper."}`)
	back()
	postAsMember(t, ts.URL, chat, key, owner, ownerID, "And again")
	waitFor(t, "another", func() bool { return calls() == 2 && len(botReplies(t, s, chat, key, "Sunny")) == 2 })
	mu.Lock()
	if strings.Contains(asked[0], "lighthouse") || !strings.Contains(asked[1], "lighthouse") {
		t.Error("the second answer should have been the first one asked for by the new words")
	}
	mu.Unlock()

	// AI off: it stays for commands, and asks the model nothing more.
	adminPost(t, ts.URL+"/api/admin/settings", `{"ai_enabled":false}`)
	back()
	postAsMember(t, ts.URL, chat, key, owner, ownerID, "Still there?")
	postAsMember(t, ts.URL, chat, key, owner, ownerID, "/help")
	waitFor(t, "the command's answer", func() bool { return len(botReplies(t, s, chat, key, "Sunny")) >= 3 })
	if n := calls(); n != 2 {
		t.Errorf("the model was asked %d times, want 2", n)
	}
}
