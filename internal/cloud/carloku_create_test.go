package cloud

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/httpjson"
	"lchat/internal/tokens"
)

// 🤖 The Carloku create path end to end against fakes: the console
// (consoleFake), a new space's public address, and the push relay.

type spaceFake struct {
	mu      sync.Mutex
	ready   bool
	bearers []string
	names   []string
	invites int
}

func newSpaceFake(t *testing.T) (*spaceFake, *httptest.Server) {
	f := &spaceFake{ready: true}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/version", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.ready {
			w.WriteHeader(http.StatusNotFound) // the old box, or nothing yet
			return
		}
		w.Header().Set("X-Carlos-Version", "v0.43.4")
		httpjson.Write(w, http.StatusOK, map[string]any{"build": "x"})
	})
	mux.HandleFunc("POST /api/admin/key-invites", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.bearers = append(f.bearers, tokens.Bearer(r))
		f.invites++
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
	})
	mux.HandleFunc("POST /api/admin/group", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		var b struct{ Name string }
		json.NewDecoder(r.Body).Decode(&b)
		f.names = append(f.names, b.Name)
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
	})
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)
	return f, ts
}

type relayFake struct {
	mu     sync.Mutex
	tokens map[string]string // id → label
	n      int
}

func newRelayFake(t *testing.T) (*relayFake, *pushRelay) {
	f := &relayFake{tokens: map[string]string{}}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/admin/tokens", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		var b struct{ Label string }
		json.NewDecoder(r.Body).Decode(&b)
		f.n++
		id := "t" + string(rune('0'+f.n))
		f.tokens[id] = b.Label
		httpjson.Write(w, http.StatusOK, map[string]any{"id": id, "label": b.Label, "token": "relay-" + id})
	})
	mux.HandleFunc("GET /api/admin/tokens", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		list := []map[string]string{}
		for id, l := range f.tokens {
			list = append(list, map[string]string{"id": id, "label": l})
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"tokens": list})
	})
	mux.HandleFunc("DELETE /api/admin/tokens/{id}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		delete(f.tokens, r.PathValue("id"))
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
	})
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)
	return f, &pushRelay{url: ts.URL, adminToken: "relay-admin", http: ts.Client()}
}

type carlokuRig struct {
	s       *server
	console *consoleFake
	space   *spaceFake
	relay   *relayFake
	caller  string
}

func newCarlokuRig(t *testing.T) *carlokuRig {
	t.Helper()
	db := openTestStore(t)
	console, cts := newConsoleFake(t)
	op, inst := console.clients(cts)
	space, sts := newSpaceFake(t)
	relay, push := newRelayFake(t)
	_, caller, err := db.mintCallerToken("home")
	if err != nil {
		t.Fatal(err)
	}
	s := &server{db: db, baseDomain: "11ch.at", carloku: op, carlokuProv: inst, carlokuChannel: "edge",
		push: push, usageURL: "https://cloud.example/api/usage",
		storageCaps:  map[string]int64{"free": 10e9},
		spaceBaseFor: func(string) string { return sts.URL }, spaceHTTP: sts.Client(),
		readyTimeout: 300 * time.Millisecond, readyPoll: 20 * time.Millisecond}
	return &carlokuRig{s: s, console: console, space: space, relay: relay, caller: caller}
}

func (r *carlokuRig) create(t *testing.T, body string) (int, map[string]any) {
	t.Helper()
	req := httptest.NewRequest("POST", "/api/instances", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+r.caller)
	w := httptest.NewRecorder()
	r.s.handler().ServeHTTP(w, req)
	raw, _ := io.ReadAll(w.Body)
	out := map[string]any{}
	json.Unmarshal(raw, &out)
	return w.Code, out
}

func TestCarlokuCreateSpace(t *testing.T) {
	r := newCarlokuRig(t)
	code, out := r.create(t, `{"requester":"u1","name":"Book club"}`)
	if code != http.StatusCreated {
		t.Fatalf("create: %d %v", code, out)
	}
	host, _ := out["host"].(string)
	label := carlokuLabel(host)
	if !strings.HasSuffix(host, ".11ch.at") || out["url"] != "https://"+host || !strings.Contains(out["setup_link"].(string), "/join/setup#") {
		t.Fatalf("answer: %v", out)
	}
	b := r.console.bundles[label]
	for k, want := range map[string]string{"LCHAT_ENTITLEMENT": "free", "LCHAT_BLOB_QUOTA_BYTES": "10000000000",
		"LCHAT_PAID_SEATS": "0", "LCHAT_GROUP_NAME": "Book club", "LCHAT_METER_URL": "https://cloud.example/api/usage"} {
		if b[k].Kind != "env" || b[k].Value != want {
			t.Fatalf("%s = %+v, want plain %q", k, b[k], want)
		}
	}
	admin := r.console.opened(t, label, "LCHAT_ADMIN_TOKEN")
	if len(r.space.bearers) != 1 || r.space.bearers[0] != admin {
		t.Fatal("the setup invite wasn't minted with the sealed admin token")
	}
	if v := r.console.opened(t, label, "LCHAT_VAPID_KEYS"); strings.Count(v, ":") != 1 {
		t.Fatalf("vapid pair %q", v)
	}
	if r.console.opened(t, label, "LCHAT_PUSH_RELAY_TOKEN") != "relay-t1" || r.relay.tokens["t1"] != host {
		t.Fatalf("push token: %v", r.relay.tokens)
	}
	id, ok := r.s.db.spaceByMeterToken(r.console.opened(t, label, "LCHAT_METER_TOKEN"))
	if !ok {
		t.Fatal("the sealed meter token isn't the recorded one")
	}
	if m, _ := r.s.db.spaceBillingByID(id); m.Host != host {
		t.Fatalf("ledger row not finalized: %+v", m)
	}
	if r.console.instances[host] != label || !r.console.has("create "+host+" env="+label+" ch=edge") {
		t.Fatalf("instance: %v", r.console.log)
	}
}

// A sqid that equals an existing bundle (a custom label) burns the id and
// lands on the next one.
func TestCarlokuCreateRetriesATakenLabel(t *testing.T) {
	r := newCarlokuRig(t)
	first, _ := spaceSlug(1)
	r.console.bundles[first] = map[string]carlokuVar{"X": {Key: "X", Kind: "env", Value: "1"}}
	code, out := r.create(t, `{"requester":"u1"}`)
	if code != http.StatusCreated {
		t.Fatalf("create: %d %v", code, out)
	}
	second, _ := spaceSlug(2)
	if out["host"] != second+".11ch.at" {
		t.Fatalf("host %v, want the second id's", out["host"])
	}
	if r.console.bundles[first]["X"].Value != "1" {
		t.Fatal("the existing bundle was touched")
	}
	if _, _, _, ok, _ := r.s.db.spaceByHost(first + ".11ch.at"); ok {
		t.Fatal("the burned id kept a row")
	}
}

// A space that never comes up is undone: instance gone, bundle emptied,
// push token revoked, ledger row deleted.
func TestCarlokuCreateUndoesWhenNeverReady(t *testing.T) {
	r := newCarlokuRig(t)
	r.space.ready = false
	code, _ := r.create(t, `{"requester":"u1"}`)
	if code != http.StatusBadGateway {
		t.Fatalf("create: %d", code)
	}
	slug, _ := spaceSlug(1)
	if len(r.console.instances) != 0 || !r.console.has("delete "+slug+".11ch.at") {
		t.Fatalf("instance left: %v", r.console.log)
	}
	if len(r.console.bundles[slug]) != 0 || len(r.relay.tokens) != 0 {
		t.Fatalf("left behind: bundle %v, push %v", r.console.bundles[slug], r.relay.tokens)
	}
	if n, _ := r.s.db.countSpaces(); n != 0 {
		t.Fatalf("%d ledger rows left", n)
	}
}

func TestCarlokuCreateNoCapacity(t *testing.T) {
	r := newCarlokuRig(t)
	r.console.full = true
	if code, out := r.create(t, `{"requester":"u1"}`); code != http.StatusServiceUnavailable || out["error"] != "at_capacity" {
		t.Fatalf("full platform: %d %v", code, out)
	}
	slug, _ := spaceSlug(1)
	if len(r.console.bundles[slug]) != 0 {
		t.Fatal("bundle left behind")
	}
}

// Paused: members get try-again-later and nothing is written; the admin
// drill still creates, and never hands the setup link out.
func TestCarlokuPauseAndDrill(t *testing.T) {
	r := newCarlokuRig(t)
	r.s.creationPaused = true
	r.s.adminHash = tokens.Hash("adm")
	if code, out := r.create(t, `{"requester":"u1"}`); code != http.StatusServiceUnavailable || out["error"] != "at_capacity" {
		t.Fatalf("paused: %d %v", code, out)
	}
	if len(r.console.log) != 0 {
		t.Fatalf("a paused create reached Carloku: %v", r.console.log)
	}
	req := httptest.NewRequest("POST", "/api/admin/drill/create", nil)
	req.Header.Set("Authorization", "Bearer adm")
	w := httptest.NewRecorder()
	r.s.handler().ServeHTTP(w, req)
	if w.Code != http.StatusCreated || strings.Contains(w.Body.String(), "join/setup") ||
		!strings.Contains(w.Body.String(), `"setup_link_minted":true`) {
		t.Fatalf("drill: %d %s", w.Code, w.Body.String())
	}
}

// Demos are refused on this path; a name a bundle can't carry goes through
// the admin API.
func TestCarlokuDemoRefusedAndQuotedName(t *testing.T) {
	r := newCarlokuRig(t)
	r.s.demoTTL = time.Hour
	if code, out := r.create(t, `{"requester":"u1","kind":"demo"}`); code != http.StatusNotImplemented || out["error"] != "demo_unavailable" {
		t.Fatalf("demo: %d %v", code, out)
	}
	code, out := r.create(t, `{"requester":"u1","name":"Paul's \"crew\""}`)
	if code != http.StatusCreated {
		t.Fatalf("create: %d %v", code, out)
	}
	if _, inBundle := r.console.bundles[carlokuLabel(out["host"].(string))]["LCHAT_GROUP_NAME"]; inBundle {
		t.Fatal("a quoted name went into the bundle")
	}
	if len(r.space.names) != 1 || r.space.names[0] != `Paul's "crew"` {
		t.Fatalf("names through the API: %v", r.space.names)
	}
}
