package slackapi

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"sync/atomic"
	"testing"

	"lchat/internal/slackexport"
)

// fakeSlack serves just enough of the Web API: cursor pagination on users and
// history, a threaded conversation, an empty archived channel, and one 429.
func fakeSlack(t *testing.T, calls *map[string]*int32, rateLimited *atomic.Bool) *httptest.Server {
	t.Helper()
	count := func(method string) {
		if _, ok := (*calls)[method]; !ok {
			var n int32
			(*calls)[method] = &n
		}
		atomic.AddInt32((*calls)[method], 1)
	}
	mux := http.NewServeMux()
	handle := func(method string, fn func(r *http.Request) string) {
		mux.HandleFunc("/"+method, func(w http.ResponseWriter, r *http.Request) {
			count(method)
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, fn(r))
		})
	}
	handle("auth.test", func(*http.Request) string {
		return `{"ok":true,"team":"Tito"}`
	})
	handle("users.list", func(r *http.Request) string {
		if r.URL.Query().Get("cursor") == "" {
			return `{"ok":true,"members":[{"id":"U1","name":"paulca","profile":{"display_name":"Paul"}}],
			         "response_metadata":{"next_cursor":"page2"}}`
		}
		return `{"ok":true,"members":[{"id":"U2","name":"doc","profile":{"display_name":"Doc"}}]}`
	})
	handle("conversations.list", func(*http.Request) string {
		return `{"ok":true,"channels":[
			{"id":"C1","name":"general","topic":{"value":"hq"}},
			{"id":"C2","name":"graveyard","is_archived":true}]}`
	})
	handle("conversations.members", func(r *http.Request) string {
		if r.URL.Query().Get("channel") == "C1" {
			return `{"ok":true,"members":["U1","U2"]}`
		}
		return `{"ok":true,"members":[]}`
	})
	handle("conversations.history", func(r *http.Request) string {
		if r.URL.Query().Get("channel") != "C1" {
			return `{"ok":true,"messages":[]}`
		}
		if r.URL.Query().Get("cursor") == "" {
			// newest-first, like the real API; the parent advertises a thread
			return `{"ok":true,"messages":[
				{"type":"message","user":"U2","text":"later","ts":"1700100000.000200"},
				{"type":"message","user":"U1","text":"root","ts":"1700000000.000100",
				 "thread_ts":"1700000000.000100","reply_count":1,
				 "reactions":[{"name":"+1","users":["U2"]}]}],
				"response_metadata":{"next_cursor":"more"}}`
		}
		return `{"ok":true,"messages":[
			{"type":"message","user":"U1","text":"oldest","ts":"1690000000.000100"}]}`
	})
	handle("conversations.replies", func(*http.Request) string {
		return `{"ok":true,"messages":[
			{"type":"message","user":"U1","text":"root","ts":"1700000000.000100","thread_ts":"1700000000.000100"},
			{"type":"message","user":"U2","text":"the reply","ts":"1700000500.000300","thread_ts":"1700000000.000100"}]}`
	})
	// One 429 on the first history call, to prove Retry-After is honoured.
	wrapped := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/conversations.history" && rateLimited.CompareAndSwap(false, true) {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		mux.ServeHTTP(w, r)
	})
	ts := httptest.NewServer(wrapped)
	t.Cleanup(ts.Close)
	return ts
}

func TestFetchMirrorsWorkspace(t *testing.T) {
	calls := map[string]*int32{}
	var limited atomic.Bool
	api := fakeSlack(t, &calls, &limited)
	dir := t.TempDir() + "/snap"

	c := &Client{Token: "xoxp-test", Base: api.URL, Logf: t.Logf}
	team, err := c.Fetch(dir)
	if err != nil {
		t.Fatalf("Fetch: %v", err)
	}
	if team != "Tito" {
		t.Fatalf("team: %q", team)
	}
	if !limited.Load() {
		t.Fatal("the 429 path never fired")
	}

	// The snapshot parses with the ZIP parser, unchanged.
	ex, err := slackexport.Parse(os.DirFS(dir))
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	if len(ex.Users) != 2 || ex.Users["U1"].Name != "Paul" {
		t.Fatalf("users: %+v", ex.Users)
	}
	if len(ex.Channels) != 2 {
		t.Fatalf("channels: %d", len(ex.Channels))
	}
	general := ex.Channels[0]
	if general.Name != "general" || len(general.Members) != 2 {
		t.Fatalf("general: %+v", general)
	}
	// 4 messages: oldest, root, the fetched thread reply, later — sorted, with
	// the reply carrying its root and the reaction surviving the round trip.
	if len(general.Messages) != 4 {
		t.Fatalf("messages: %+v", general.Messages)
	}
	if general.Messages[0].Text != "oldest" || general.Messages[3].Text != "later" {
		t.Fatalf("order: %+v", general.Messages)
	}
	if reply := general.Messages[2]; reply.Text != "the reply" || reply.ThreadTS != "1700000000.000100" {
		t.Fatalf("reply: %+v", reply)
	}
	if root := general.Messages[1]; len(root.Reactions) != 1 || root.Reactions[0].Emoji != "👍" {
		t.Fatalf("reactions: %+v", root.Reactions)
	}
	if empty := ex.Channels[1]; len(empty.Messages) != 0 || len(empty.Members) != 0 {
		t.Fatalf("archived husk: %+v", empty)
	}

	// Resume: a second Fetch refreshes users/channels but never refetches a
	// completed channel's history.
	before := atomic.LoadInt32(calls["conversations.history"])
	if _, err := c.Fetch(dir); err != nil {
		t.Fatalf("re-Fetch: %v", err)
	}
	if after := atomic.LoadInt32(calls["conversations.history"]); after != before {
		t.Fatalf("resume refetched history: %d → %d", before, after)
	}

	// A snapshot never mixes workspaces.
	c2 := &Client{Token: "xoxp-test", Base: api.URL, Logf: t.Logf}
	state := loadState(dir)
	state.Team = "SomeoneElse"
	if err := saveState(dir, state); err != nil {
		t.Fatal(err)
	}
	if _, err := c2.Fetch(dir); err == nil {
		t.Fatal("wrong-workspace snapshot accepted")
	}
}
