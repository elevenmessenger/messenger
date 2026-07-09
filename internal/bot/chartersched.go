package bot

// The charter scheduler: how member bots act on their own clock, with no new
// server surface. The server's existing scheduled-message queue is the alarm:
// the charter host encrypts a bot.tick under its own SELF-THREAD key and asks
// the server to deliver it at the due moment (miniapps.go). Delivery arrives
// as an ordinary msg frame, handleTyped routes it here, the charter's task
// runs, and the next occurrence is re-armed. Because the queue is server-side,
// alarms survive sidecar restarts for free — every connect (and a slow
// background tick) reconciles charters against pending alarms. The server
// learns only (thread, time), which it already learns for every reminder.

import (
	"time"

	"lchat/internal/e2ee"
)

// tickPayload is the decrypted shape of one alarm. Bot is the charter id it
// fires (the store id, not the slug).
type tickPayload struct {
	Type string `json:"type"` // "bot.tick"
	Bot  string `json:"bot"`
	TS   int64  `json:"ts"`
}

// charterReconcile makes reality match the store: every live (un-paused)
// charter has exactly one pending alarm in the self-thread; alarms for
// deleted, paused, or duplicated charters are cancelled. atConnect runs on
// the frame goroutine and may create the self-thread; the background ticker
// passes false and only ever reads the snapshot.
func (r *Runtime) charterReconcile(atConnect bool) {
	var selfID string
	var selfKey []byte
	if atConnect {
		id, key, err := r.ensureSelfThread()
		if err != nil {
			r.logf("charters: self thread: %v", err)
			return
		}
		selfID, selfKey = id, key
	} else {
		id, key, ok := r.selfThread()
		if !ok {
			return // never connected as host yet
		}
		selfID, selfKey = id, key
	}
	instKey, err := r.instanceKey()
	if err != nil {
		// Normal before any member has granted the instance key — nothing to
		// run yet anyway (charters are sealed under it). Nudge online holders
		// (an open tab grants on the spot), so the host heals without anyone
		// reloading.
		r.logf("charters: instance key not held yet (%v)", err)
		r.nudgeInstanceKey()
		return
	}
	entries, err := r.listCharters(instKey)
	if err != nil {
		r.logf("charters: list: %v", err)
		return
	}
	live := map[string]*Charter{}
	for _, e := range entries {
		if !e.Charter.Paused {
			live[e.ID] = e.Charter
		}
	}
	pending, err := r.listSchedules(selfID)
	if err != nil {
		r.logf("charters: pending: %v", err)
		return
	}
	armed := map[string]bool{}
	for _, p := range pending {
		var tp tickPayload
		if e2ee.DecryptJSON(selfKey, p.Blob, &tp) != nil || tp.Type != "bot.tick" {
			continue
		}
		if live[tp.Bot] == nil || armed[tp.Bot] {
			// An alarm for a bot that's gone/paused, or a duplicate (a crash
			// re-armed twice): cancel it.
			_ = r.unschedule(p.ID)
			continue
		}
		armed[tp.Bot] = true
	}
	now := time.Now()
	for id, c := range live {
		if armed[id] {
			continue
		}
		r.armCharter(selfID, selfKey, id, c.Schedule.next(now))
	}
}

// armCharter queues one alarm for a charter.
func (r *Runtime) armCharter(selfID string, selfKey []byte, charterID string, when time.Time) {
	payload := map[string]any{"type": "bot.tick", "bot": charterID, "ts": time.Now().UnixMilli()}
	if _, err := r.schedule(selfID, selfKey, payload, when); err != nil {
		r.logf("charters: arm %s: %v", charterID, err)
	}
}

// charterTick fires one delivered alarm (frame goroutine, via handleTyped).
// The charter is re-read from the store first — it may have been edited,
// paused, or deleted since the alarm was set — and the NEXT occurrence is
// armed before the run, so a task that crashes the process can't silence the
// bot forever (a duplicate alarm from that ordering is dropped by reconcile).
func (r *Runtime) charterTick(selfID string, selfKey []byte, tp *tickPayload) {
	instKey, err := r.instanceKey()
	if err != nil {
		r.logf("charters: tick %s: instance key: %v", tp.Bot, err)
		return
	}
	c, err := r.fetchCharter(tp.Bot, instKey)
	if err != nil {
		r.logf("charters: tick %s: %v", tp.Bot, err)
		return
	}
	if c == nil || c.Paused {
		return // deleted or paused since the alarm was set — don't re-arm
	}
	r.armCharter(selfID, selfKey, tp.Bot, c.Schedule.next(time.Now()))

	key, ok := r.threadKeyFor(c.Thread)
	if !ok {
		r.logf("charters: %s: no key for thread %s — skipping run", c.Name, c.Thread)
		return
	}
	r.logf("charters: running %s (%s)", c.Name, c.Schedule.Summary())
	text, card, err := r.execTask(c.Title, &c.Task)
	if err != nil {
		r.logf("charters: %s: %v", c.Name, err)
		return
	}
	if text == "" {
		r.logf("charters: %s: empty result — nothing posted", c.Name)
		return
	}
	r.postTaskResult(c.Thread, key, c.Title, &c.Task, text, card)
}

// threadKeyFor returns the unwrapped key for a thread the bot holds. Frame
// goroutine only (r.keys).
func (r *Runtime) threadKeyFor(threadID string) ([]byte, bool) {
	e, ok := r.keys[threadID]
	if !ok {
		// A thread created since the last loadThreads (e.g. by our own builder
		// goroutine): one refresh is cheap and self-heals.
		r.loadThreads()
		e, ok = r.keys[threadID]
	}
	if !ok {
		return nil, false
	}
	return e.key, true
}
