package agents

import (
	"context"
	"strings"
	"sync"
	"time"

	"lchat/internal/client"
)

// maxTurnText keeps a session.turn's payload safely under the server's 64K
// blob cap (ciphertext is base64 of the JSON payload plus overhead). A turn
// this long is pathological anyway; the tail carries the detail.
const maxTurnText = 40000

// Bridge is the running sidecar: one E2EE member (@claude) fronting this
// machine's Claude Code sessions to every group the config grants.
type Bridge struct {
	// OnReady, if set, fires each time the bridge finishes connecting (tests
	// wait on it; live frames sent before the connect are only seen via
	// catch-up on the NEXT connect, so callers who race sends need it).
	OnReady func()

	cfg  *Config
	cl   *client.Client
	logf func(string, ...any)
	uid  string

	mu       sync.Mutex
	sessions map[string]*session // by session id
}

// New wires a bridge onto a member client. The caller owns the session file
// (bot.EnsureSession) exactly as the other sidecars do.
func New(base string, sess *client.Session, cfg *Config, logf func(string, ...any)) *Bridge {
	b := &Bridge{cfg: cfg, logf: logf, sessions: map[string]*session{}}
	b.cl = &client.Client{Base: base, Session: sess, Logf: logf}
	b.cl.OnMessage = b.onMessage
	b.cl.OnEvent = b.onEvent
	return b
}

// Run connects and serves until ctx is cancelled. Sessions the bridge spawned
// are closed on the way out — their worktrees are only removed by an explicit
// session.end, so a bridge restart leaves work in place and the CLI's own
// session files resumable.
func (b *Bridge) Run(ctx context.Context) error {
	if b.uid == "" {
		if uid, err := b.cl.Me(); err == nil {
			b.uid = uid
		}
	}
	// Bury before serving: a session's process dies with the bridge, but the
	// board is folded from a durable log that still says "running". The spec's
	// worst failure mode is a dead session that keeps reading live, so on every
	// connect we mark any session we don't actually own as dead. (Sessions this
	// process spawned are in b.sessions and are left alone, so a reconnect
	// mid-session is harmless.)
	b.cl.OnReady = func() {
		b.buryOrphans()
		if b.OnReady != nil {
			b.OnReady()
		}
	}
	err := b.cl.Run(ctx)
	b.mu.Lock()
	open := make([]*session, 0, len(b.sessions))
	for _, s := range b.sessions {
		open = append(open, s)
	}
	b.mu.Unlock()
	for _, s := range open {
		s.mu.Lock()
		ended := s.ended
		s.mu.Unlock()
		if !ended {
			// Terminate the process but keep the worktree: only session.end
			// means close-and-clean; a dying bridge must not eat work.
			wt := s.worktree
			s.worktree = ""
			s.close(b.logf)
			s.worktree = wt
		}
	}
	return err
}

// onMessage is the conversational trigger: an "@claude …" message in a
// configured group steers the live session (or births one — the spec's
// conversational birth). The bridge only ever acts on members' typed text and
// events; session OUTPUT lands in chat as content, never as commands.
func (b *Bridge) onMessage(m client.Message) {
	if m.Mine {
		return
	}
	group, ok := b.cfg.Groups[m.ThreadID]
	if !ok {
		return
	}
	text := strings.TrimSpace(m.Text)
	if text == "" {
		return
	}
	live := b.liveSessions(m.ThreadID)

	// A REPLY to something a session said is steering, no mention needed —
	// answering in place is what a room does, and re-@-ing the same colleague
	// every turn is the clunky part. A reply inside a thread names the
	// thread's ROOT (chat.js replyTarget), so a thread hanging off a session's
	// message keeps steering that session for as long as it runs.
	if s := b.replyTarget(m, live); s != nil {
		b.steer(s, m.Name, text)
		return
	}

	lower := strings.ToLower(text)
	if !strings.HasPrefix(lower, "@claude") {
		return
	}
	prompt := strings.TrimSpace(text[len("@claude"):])
	if prompt == "" {
		return
	}
	switch len(live) {
	case 0:
		if len(group.Roots) == 0 {
			b.reply(m.ThreadID, "This group has no project roots configured on the workstation.")
			return
		}
		s, err := b.spawn(m.ThreadID, group.Roots[0], slugify(prompt), m.Name)
		if err != nil {
			b.logf("agents: spawn: %v", err)
			b.reply(m.ThreadID, "Couldn't start a session on the workstation — check the bridge log.")
			return
		}
		b.steer(s, m.Name, prompt)
	case 1:
		b.steer(live[0], m.Name, prompt)
	default:
		// Several desks: chat-only routing (reply-pinning, composer chips) is
		// client work still to come, so be honest rather than guess a target.
		b.reply(m.ThreadID, "Several sessions are live — steer one from the Agents board for now.")
	}
}

// onEvent handles members' typed steering events (the board's emits, and —
// once composer routing ships — the prompt-is-the-message path).
func (b *Bridge) onEvent(e client.Event) {
	if uid, _ := e.Payload["uid"].(string); uid != "" && uid == b.uid {
		return // our own echo
	}
	if _, ok := b.cfg.Groups[e.ThreadID]; !ok {
		return
	}
	id, _ := e.Payload["id"].(string)
	switch e.Type {
	case "session.prompt":
		text, _ := e.Payload["text"].(string)
		name, _ := e.Payload["name"].(string)
		if s := b.session(id); s != nil && text != "" {
			b.steer(s, name, text)
		}
	case "session.end":
		if s := b.session(id); s != nil {
			// The member's event is the durable record (the fold marks the
			// session ended); the bridge's job is the machine side — end the
			// process and remove the worktree (close-session-closes-worktree).
			s.close(b.logf)
			b.mu.Lock()
			delete(b.sessions, id)
			b.mu.Unlock()
		}
	}
}

// buryOrphans reads each configured group's session history and posts a dead
// status for every session that is neither ended nor running here. It folds
// only what it needs — the latest state per id — mirroring the app's reducer
// rules (ended is terminal).
func (b *Bridge) buryOrphans() {
	for threadID := range b.cfg.Groups {
		events, err := b.cl.Events(threadID, "session.")
		if err != nil {
			b.logf("agents: bury: %v", err)
			continue
		}
		state := map[string]string{} // session id -> latest state
		for _, e := range events {
			id, _ := e["id"].(string)
			if id == "" {
				continue
			}
			switch e["type"] {
			case "session.spawn":
				if _, seen := state[id]; !seen {
					state[id] = "running"
				}
			case "session.status":
				if st, _ := e["state"].(string); st != "" && state[id] != "ended" {
					state[id] = st
				}
			case "session.end":
				state[id] = "ended"
			}
		}
		for id, st := range state {
			if st == "ended" || st == "dead" || b.session(id) != nil {
				continue
			}
			b.post(threadID, map[string]any{"type": "session.status", "id": id, "state": "dead", "activity": ""})
		}
	}
}

// replyTarget resolves the session a reply is answering, or nil if the reply
// isn't aimed at one. The quoted message is ours if it was written by this
// member (a plain reply from the bridge) or by the Agents app (a session.turn
// projected into the feed carries the app's name, not the member's); its
// snippet opens with the session's own "[name] " tag, which picks the desk
// when several are live. With exactly one live session and no usable tag, the
// answer is unambiguous anyway.
func (b *Bridge) replyTarget(m client.Message, live []*session) *session {
	if m.ReplyTo == nil || len(live) == 0 {
		return nil
	}
	if m.ReplyTo.Name != b.cl.Session.Name && m.ReplyTo.Name != agentsAppTitle {
		return nil
	}
	if tag := sessionTag(m.ReplyTo.Snippet); tag != "" {
		for _, s := range live {
			if s.name == tag {
				return s
			}
		}
		return nil // named a session that is no longer running — don't guess
	}
	if len(live) == 1 {
		return live[0]
	}
	return nil
}

// agentsAppTitle is how the web attributes a session's projected bubble (the
// app's title, web/static/apps/agents.js) — the name a reply to one quotes.
const agentsAppTitle = "Agents"

// sessionTag reads the leading "[name] " a projected session line carries.
func sessionTag(snippet string) string {
	snippet = strings.TrimSpace(snippet)
	if !strings.HasPrefix(snippet, "[") {
		return ""
	}
	if end := strings.Index(snippet, "]"); end > 1 {
		return snippet[1:end]
	}
	return ""
}

func (b *Bridge) session(id string) *session {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.sessions[id]
}

func (b *Bridge) liveSessions(threadID string) []*session {
	b.mu.Lock()
	defer b.mu.Unlock()
	var out []*session
	for _, s := range b.sessions {
		s.mu.Lock()
		ended := s.ended
		s.mu.Unlock()
		if s.threadID == threadID && !ended {
			out = append(out, s)
		}
	}
	return out
}

// spawn births a scoped session under a configured root and announces it.
func (b *Bridge) spawn(threadID, root, name, by string) (*session, error) {
	s := &session{
		id:       newSessionID(),
		name:     name,
		flavor:   "scoped",
		threadID: threadID,
		root:     root,
		sink:     b.onAct,
	}
	if err := s.spawn(b.cfg.Command, nil, b.logf); err != nil {
		return nil, err
	}
	b.mu.Lock()
	b.sessions[s.id] = s
	b.mu.Unlock()
	// The spawn line is the session's ROOT: everything the session goes on to
	// say replies to it, so one session owns one thread. The room's top level
	// keeps one line per session instead of a session's whole transcript.
	rootSid := b.post(threadID, map[string]any{
		"type": "session.spawn", "id": s.id, "session": s.name, "flavor": s.flavor,
		"root": root, "worktree": s.worktree, "by": by,
	})
	s.mu.Lock()
	s.rootSid = rootSid
	s.mu.Unlock()
	return s, nil
}

func (b *Bridge) steer(s *session, speaker, text string) {
	if err := s.steer(speaker, text); err != nil {
		b.logf("agents: steer %s: %v", s.name, err)
		return
	}
	b.post(s.threadID, map[string]any{"type": "session.status", "id": s.id, "state": "running"})
	b.typing(s, true)
}

// typing keeps the ordinary "…is typing" beat alive while a turn is in flight.
// A turn can run for minutes, and without it the room reads a working session
// as an ignored message — the same beat any member's client sends, so it costs
// the feed nothing and needs no new primitive.
func (b *Bridge) typing(s *session, on bool) {
	s.mu.Lock()
	if s.typingStop != nil {
		close(s.typingStop)
		s.typingStop = nil
	}
	if !on || s.ended {
		s.mu.Unlock()
		b.beat(s.threadID, 0)
		return
	}
	stop := make(chan struct{})
	s.typingStop = stop
	s.mu.Unlock()
	go func() {
		t := time.NewTicker(4 * time.Second)
		defer t.Stop()
		b.beat(s.threadID, 6)
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				b.beat(s.threadID, 6)
			}
		}
	}()
}

// beat sends one relay-only chat.typing frame — the shape every client already
// renders (expiry seconds; 0 clears it now).
func (b *Bridge) beat(threadID string, expiry int) {
	if err := b.cl.SendEphemeral(threadID, map[string]any{"type": "chat.typing", "expiry": expiry}); err != nil {
		b.logf("agents: typing: %v", err)
	}
}

// onAct receives a session's translated stream acts and turns them into
// thread events: turns and status transitions durably, tool chatter as
// relay-only frames (the durable/ephemeral split is the design's
// load-bearing wall — a busy session must not bloat every member's log).
func (b *Bridge) onAct(s *session, act Act) {
	switch act.Kind {
	case "tool":
		if err := b.cl.SendEphemeral(s.threadID, map[string]any{
			"type": "session.tool", "id": s.id, "line": act.Tool,
		}); err != nil {
			// Best-effort by design: an ephemeral frame needs a live socket,
			// and losing one loses nothing durable.
			b.logf("agents: %s: tool frame: %v", s.name, err)
		}
	case "turn":
		b.typing(s, false)
		text := act.Text
		if len(text) > maxTurnText {
			text = text[:maxTurnText] + "…"
		}
		b.post(s.threadID, b.inThread(s, map[string]any{"type": "session.turn", "id": s.id, "session": s.name, "text": text}))
		b.post(s.threadID, map[string]any{"type": "session.status", "id": s.id, "state": "idle"})
	case "error":
		b.typing(s, false)
		b.post(s.threadID, b.inThread(s, map[string]any{"type": "session.turn", "id": s.id, "session": s.name, "text": "⚠️ " + act.Text}))
		b.post(s.threadID, map[string]any{"type": "session.status", "id": s.id, "state": "idle"})
	case "eof":
		b.typing(s, false)
		s.mu.Lock()
		ended := s.ended
		s.mu.Unlock()
		if !ended {
			// The process died under us — the board must say so, not linger
			// "running" (a dead bridge silently eating prompts is the worst
			// failure mode; a dead session is its little sibling).
			if s.cmd != nil {
				s.cmd.Wait()
			}
			b.post(s.threadID, map[string]any{"type": "session.status", "id": s.id, "state": "dead"})
		}
	}
}

// inThread tags an event as a reply to its session's spawn line, so the feed
// folds it into that session's thread. The ref is the ordinary replyTo shape a
// member's reply carries ({id, name, snippet}) — the projection passes it
// through, so a session's transcript threads exactly like a human one, and a
// member replying in that thread is already steering (see replyTarget).
func (b *Bridge) inThread(s *session, event map[string]any) map[string]any {
	s.mu.Lock()
	rootSid := s.rootSid
	s.mu.Unlock()
	if rootSid == 0 {
		return event
	}
	// thread:true is what makes this a THREAD member rather than an inline
	// quote — Reply and "Reply in thread" are two separate verbs, and a
	// session's transcript is a thread nobody has to open by accident.
	event["replyTo"] = map[string]any{
		"id": rootSid, "name": agentsAppTitle, "snippet": "[" + s.name + "]", "thread": true,
	}
	return event
}

// post sends one durable session event, returning the stored message id — the
// anchor a session's later events reply to (see threadRef).
func (b *Bridge) post(threadID string, event map[string]any) int64 {
	id, err := b.cl.SendEvent(threadID, event)
	if err != nil {
		b.logf("agents: post %s: %v", event["type"], err)
	}
	return id
}

func (b *Bridge) reply(threadID, text string) {
	if err := b.cl.Send(threadID, text); err != nil {
		b.logf("agents: reply: %v", err)
	}
}
