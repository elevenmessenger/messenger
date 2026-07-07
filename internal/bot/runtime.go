package bot

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"

	"lchat/internal/e2ee"
)

// Runtime is the Go port of agent/runtime.mjs's persona-agnostic core: one bot
// identity's live connection to an instance. It dials the WebSocket, unwraps
// thread keys, decrypts what arrives, and hands anything that triggers the bot
// (a DM, or an @mention in a group) to Handler — the seam where a brain plugs
// in. Today that's the deterministic command floor (CommandFloor); the recipe
// engine and the model layer slot into the same seam next (docs/bots.md).
//
// One process hosts many bots: each Runtime is self-contained (own session,
// socket, keys, cursors), so `lchat bot run` starts one goroutine per identity.
// Like every bot, it is a pure outbound client — the private key in Session
// never leaves this process, and the server only ever sees ciphertext.
type Runtime struct {
	Base    string
	Session *Session
	// Handler decides the response to a message that triggered the bot.
	// Return ok=false to stay silent.
	Handler func(Incoming) (Reply, bool)
	// Kind is what we self-declare to the server so the UI badges us honestly:
	// "bot" (deterministic, the default) or "ai" (model brain present).
	Kind string
	Logf func(format string, args ...any)

	client  *http.Client
	keys    map[string]threadEntry
	cursors map[string]int64 // threadId -> last message id we've processed
	agents  map[string]bool  // roster labels of ALL agents — never reply to one
	mention *regexp.Regexp

	wmu  sync.Mutex // coder/websocket allows one concurrent writer
	conn *websocket.Conn
}

// Incoming is one decrypted chat message. The Runtime hands the Handler every
// person-authored message it can read (that's what lets watcher recipes exist);
// Triggered says whether the bot was actually addressed — a DM, or a group
// @mention — and mention-gated handlers must check it before acting.
type Incoming struct {
	ThreadID  string
	Kind      string // "dm" or "group"
	Sender    string
	Text      string // raw text, @mention included (see mentionStripper)
	Triggered bool   // a DM, or an explicit @mention in a group
}

// Reply is what a Handler posts back: text plus optional one-tap action chips
// (the same client-whitelisted `actions` payload the Node sidecar ships).
type Reply struct {
	Text    string
	Actions []map[string]any
}

type threadEntry struct {
	key  []byte
	kind string
}

// Run connects and serves until ctx is cancelled, reconnecting with backoff on
// any drop — the same loop shape as the Node runtime's ws.on("close").
func (r *Runtime) Run(ctx context.Context) error {
	r.client = &http.Client{Timeout: 30 * time.Second}
	r.keys = map[string]threadEntry{}
	r.cursors = map[string]int64{}
	r.agents = map[string]bool{}
	r.mention = regexp.MustCompile(`(?i)(^|[^a-z0-9])@` + regexp.QuoteMeta(r.Session.Name) + `\b`)
	if r.Kind == "" {
		r.Kind = "bot"
	}
	backoff := time.Second
	for {
		start := time.Now()
		err := r.connectOnce(ctx)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		// A connection that held for a while earned a fresh backoff.
		if time.Since(start) > time.Minute {
			backoff = time.Second
		}
		r.logf("disconnected (%v); reconnecting in %s", err, backoff)
		select {
		case <-time.After(backoff):
		case <-ctx.Done():
			return ctx.Err()
		}
		backoff = min(backoff*2, 30*time.Second)
	}
}

func (r *Runtime) connectOnce(ctx context.Context) error {
	wsBase := strings.Replace(r.Base, "http", "ws", 1)
	conn, _, err := websocket.Dial(ctx, wsBase+"/ws?token="+url.QueryEscape(r.Session.Token), nil)
	if err != nil {
		return err
	}
	defer conn.CloseNow()
	// The server caps blobs at 64K; the library's 32K default would kill the
	// socket on the first big message.
	conn.SetReadLimit(256 * 1024)
	r.conn = conn
	defer func() { r.conn = nil }()

	// Same setup as the Node runtime's ws.on("open"): learn the roster's bots,
	// unwrap thread keys, declare what we are, then backfill anything missed.
	// Order matters only in that declareKind is a visible "connected and caught
	// up to here" signal; the cursor gate makes catchUp vs live frames safe in
	// any interleaving.
	r.loadAgents()
	r.loadThreads()
	r.declareKind()
	r.catchUp()
	r.logf("connected to %s", r.Base)

	// Keepalive: the server closes idle sockets and ignores "ping" frames.
	pingCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		t := time.NewTicker(30 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-t.C:
				r.send(map[string]any{"type": "ping"})
			case <-pingCtx.Done():
				return
			}
		}
	}()

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return err
		}
		r.onFrame(data)
	}
}

type wsFrame struct {
	Type      string `json:"type"`
	ThreadID  string `json:"thread_id"`
	ID        int64  `json:"id"`
	Blob      string `json:"blob"`
	Ephemeral bool   `json:"ephemeral"`
}

func (r *Runtime) onFrame(data []byte) {
	var f wsFrame
	if json.Unmarshal(data, &f) != nil {
		return
	}
	// Ignore reactions/edits/deletes/typing, and — crucially — ephemeral frames:
	// relay-only presence traffic (typing beats, live cursors) arrives as
	// type:"msg" with no id, so the type check alone would let it through and a
	// DM bot would answer every beat.
	if f.Type != "msg" || f.ThreadID == "" || f.Ephemeral {
		return
	}
	if _, ok := r.keys[f.ThreadID]; !ok {
		r.loadThreads() // a thread we were just added to
		// loadThreads baselines a new thread's cursor at its latest message —
		// which is the very frame that made us load it (the server stores
		// before it broadcasts), so the gate below would swallow it. Rewind so
		// the triggering message gets an answer; anything older stays history.
		// (The Node runtime drops this first message — a quirk, not mirrored.)
		if f.ID != 0 && r.cursors[f.ThreadID] >= f.ID {
			r.cursors[f.ThreadID] = f.ID - 1
		}
	}
	r.processMsg(f.ThreadID, f.ID, f.Blob)
}

// chatPayload is the decrypted message shape the runtime cares about. Typed
// payloads (connect.*, mini-app events) are protocol traffic, not chat lines.
type chatPayload struct {
	Type string `json:"type"`
	Name string `json:"name"`
	Text string `json:"text"`
}

// processMsg decrypts one message, advances the thread cursor, and replies if
// it's for us. Frames and catch-up pages are processed on one goroutine per
// bot, so the cursor read+advance can't race — a message delivered twice (a
// reconnect's catch-up overlapping a live frame) is dropped here instead of
// answered twice.
func (r *Runtime) processMsg(threadID string, id int64, blob string) {
	entry, ok := r.keys[threadID]
	if !ok {
		return
	}
	if id != 0 {
		if id <= r.cursors[threadID] {
			return
		}
		r.cursors[threadID] = id
	}
	var p chatPayload
	if e2ee.DecryptJSON(entry.key, blob, &p) != nil {
		return // e.g. a message from before we held the key
	}
	if p.Name == r.Session.Name {
		return // our own message, echoed back
	}
	if r.agents[p.Name] {
		return // bots never talk to bots (see loadAgents)
	}
	if p.Type != "" {
		return // a typed protocol payload (connect.*, app event), not chat text
	}
	if r.Handler == nil {
		return
	}
	rep, ok := r.Handler(Incoming{
		ThreadID:  threadID,
		Kind:      entry.kind,
		Sender:    p.Name,
		Text:      p.Text,
		Triggered: r.triggered(entry.kind, p.Text),
	})
	if !ok {
		return
	}
	r.postReply(threadID, entry.key, rep)
}

// triggered: DMs always address the bot; groups only on an explicit @Name. The
// Node runtime's listen-mode "name" (bare-name + classifier) needs the model
// brain, so it arrives with the model layer.
func (r *Runtime) triggered(kind, text string) bool {
	if kind == "dm" {
		return true
	}
	return r.mention.MatchString(text)
}

// postReply encrypts and sends one reply payload — the same wire shape the Node
// sidecar posts, so clients can't tell the implementations apart.
func (r *Runtime) postReply(threadID string, key []byte, rep Reply) {
	if rep.Text == "" && len(rep.Actions) > 0 {
		rep.Text = "Tap to apply:"
	}
	if rep.Text == "" {
		return
	}
	payload := map[string]any{"name": r.Session.Name, "text": rep.Text, "ts": time.Now().UnixMilli()}
	if len(rep.Actions) > 0 {
		payload["actions"] = rep.Actions
	}
	blob, err := e2ee.EncryptJSON(key, payload)
	if err != nil {
		r.logf("encrypt reply: %v", err)
		return
	}
	if err := r.send(map[string]any{"type": "msg", "thread_id": threadID, "blob": blob}); err != nil {
		r.logf("send reply: %v", err)
	}
}

func (r *Runtime) send(v any) error {
	r.wmu.Lock()
	defer r.wmu.Unlock()
	conn := r.conn
	if conn == nil {
		return fmt.Errorf("not connected")
	}
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return conn.Write(ctx, websocket.MessageText, data)
}

// loadAgents refreshes the never-reply-to set: a bot's mention trigger matches
// its bare name, and bot-authored text naturally names other bots — without
// this, two bots in one group ping-pong forever.
func (r *Runtime) loadAgents() {
	var rl struct {
		Roster []struct {
			Label   string `json:"label"`
			IsAgent bool   `json:"is_agent"`
		} `json:"roster"`
	}
	if err := r.get("/api/roster", &rl); err != nil {
		r.logf("loadAgents: %v", err)
		return
	}
	agents := map[string]bool{}
	for _, e := range rl.Roster {
		if e.IsAgent {
			agents[e.Label] = true
		}
	}
	r.agents = agents
}

// loadThreads caches the (unwrapped) key for any thread we don't hold yet. A
// newly-seen thread's cursor starts at its latest message, so we never reply
// to history — only to messages that arrive after we become aware of it.
func (r *Runtime) loadThreads() {
	var tl struct {
		Threads []struct {
			ID      string `json:"id"`
			Kind    string `json:"kind"`
			Wrapped string `json:"wrapped"`
		} `json:"threads"`
	}
	if err := r.get("/api/threads", &tl); err != nil {
		r.logf("loadThreads: %v", err)
		return
	}
	for _, t := range tl.Threads {
		if t.Wrapped == "" {
			continue
		}
		if _, ok := r.keys[t.ID]; ok {
			continue
		}
		keyB64, err := e2ee.UnwrapThreadKey(t.Wrapped, r.Session.UserPriv)
		if err != nil {
			r.logf("load thread %s: %v", t.ID, err)
			continue
		}
		key, err := e2ee.ImportKey(keyB64)
		if err != nil {
			r.logf("load thread %s: %v", t.ID, err)
			continue
		}
		r.keys[t.ID] = threadEntry{key: key, kind: t.Kind}
		var ml struct {
			Messages []struct {
				ID int64 `json:"id"`
			} `json:"messages"`
		}
		if err := r.get("/api/messages?thread="+url.QueryEscape(t.ID)+"&limit=1", &ml); err == nil {
			for _, m := range ml.Messages {
				if m.ID > r.cursors[t.ID] {
					r.cursors[t.ID] = m.ID
				}
			}
		}
	}
}

// catchUp processes anything that arrived while disconnected, so a message
// sent during a reconnect blip still gets a reply. Cursors start at each
// thread's latest on first sight, so the initial connect backfills nothing.
func (r *Runtime) catchUp() {
	for threadID := range r.keys {
		var ml struct {
			Messages []struct {
				ID   int64  `json:"id"`
				Blob string `json:"blob"`
			} `json:"messages"`
		}
		path := fmt.Sprintf("/api/messages?thread=%s&after=%d", url.QueryEscape(threadID), r.cursors[threadID])
		if err := r.get(path, &ml); err != nil {
			r.logf("catchUp %s: %v", threadID, err)
			continue
		}
		for _, m := range ml.Messages {
			r.processMsg(threadID, m.ID, m.Blob)
		}
	}
}

// declareKind self-reports what we are so the UI badges us honestly. Re-declared
// on every connect, best-effort.
func (r *Runtime) declareKind() {
	body, _ := json.Marshal(map[string]string{"token": r.Session.Token, "kind": r.Kind})
	resp, err := r.client.Post(r.Base+"/api/bot-config", "application/json", strings.NewReader(string(body)))
	if err != nil {
		r.logf("declareKind: %v", err)
		return
	}
	resp.Body.Close()
}

func (r *Runtime) get(path string, out any) error {
	sep := "?"
	if strings.Contains(path, "?") {
		sep = "&"
	}
	resp, err := r.client.Get(r.Base + path + sep + "token=" + url.QueryEscape(r.Session.Token))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func (r *Runtime) logf(format string, args ...any) {
	if r.Logf != nil {
		r.Logf("["+r.Session.Name+"] "+format, args...)
	}
}
