package bot

// Catching up: answering what was said while the bot wasn't there, whether the
// socket dropped or the whole process stopped.
//
// Each message is answered once, wherever the stop came:
//
//   - The id of the last message dealt with in each thread is saved (only ids,
//     internal/client/seen.go) once it has been answered, or once there turned
//     out to be nothing to say. A stop while a reply is being written leaves the
//     message unsaved, so it's answered after the restart.
//   - An answer carries, inside its encrypted payload, the id of what it answers.
//     So a stop after posting and before saving shows in the thread itself.
//
// An answer the space can't take is kept, and the connection ended: connecting
// again, with its waits, is how it's tried again. Carrying on would lose it, as
// the next message moves the thread past it.
//
// A reply that failed, because the model or its key did, counts as dealt with.
// Otherwise the first good key would set off answers to everything said since.
//
// Nobody gets a pile of answers to old questions: a message has to be recent,
// and only the newest few are answered, in each thread and altogether.

import (
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"slices"
	"time"

	"lchat/internal/client"
	"lchat/internal/e2ee"
)

const (
	catchUpAge    = 30 * time.Minute // older than this, a question is left alone
	catchUpThread = 3                // answers in one thread
	catchUpTotal  = 10               // answers altogether, each time it connects
	catchUpWindow = 200              // how far back it looks, the most the server gives
	flowFloor     = 15 * time.Minute // how long a scripted flow can keep the floor
	tooFastPause  = 3 * time.Second  // after the space says it's posting too fast
)

// errOwed ends a connection on which an answer couldn't be posted.
var errOwed = errors.New("an answer couldn't be posted")

// received is one message being dealt with.
type received struct {
	id   int64
	at   time.Time // when it was sent
	late bool      // found by catchUp, rather than as it arrived
}

// missedMsg is one message from a thread's recent past, opened.
type missedMsg struct {
	received
	blob string
	chatPayload
	Answers int64 `json:"answers"`
}

// loadThreads caches the (unwrapped) key for any thread we don't hold yet. A
// newly-seen thread's cursor starts at its latest message, so we never reply
// to history — only to messages that arrive after we become aware of it, or
// that arrived since the last process stopped (startAt).
func (r *Runtime) loadThreads() {
	var tl struct {
		Threads []struct {
			ID        string `json:"id"`
			Kind      string `json:"kind"`
			CreatedAt int64  `json:"created_at"`
			Wrapped   string `json:"wrapped"`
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
		var ml struct {
			Messages []struct {
				ID int64 `json:"id"`
			} `json:"messages"`
		}
		if err := r.get("/api/messages?thread="+url.QueryEscape(t.ID)+"&limit=1", &ml); err != nil {
			// Without knowing where it's up to, everything in it would look new.
			r.logf("load thread %s: %v", t.ID, err)
			continue
		}
		var latest int64
		for _, m := range ml.Messages {
			latest = max(latest, m.ID)
		}
		r.keys[t.ID] = threadEntry{key: key, kind: t.Kind}
		r.cursors[t.ID] = r.startAt(t.ID, t.CreatedAt, latest)
	}
}

// startAt is the last message a thread is taken to have been dealt with up to,
// when the bot first learns of the thread.
func (r *Runtime) startAt(threadID string, created, latest int64) int64 {
	if !r.resuming || r.saved == nil {
		return latest // new to us, or nothing has been saved yet: what's there is history
	}
	if id, ok := r.saved[threadID]; ok {
		return id
	}
	// Started while the bot was away, if it's that new. Otherwise it's an older
	// one we've just been added to, and what's there isn't for us.
	if time.Since(time.Unix(created, 0)) < catchUpAge {
		return 0
	}
	return latest
}

// loadSeen reads what the last process had dealt with.
func (r *Runtime) loadSeen() {
	r.resuming = true
	if r.SeenPath == "" {
		return
	}
	var err error
	if r.saved, err = client.LoadSeen(r.SeenPath); err != nil {
		r.logf("catch up: starting from now: %v", err)
	}
}

// saveSeen saves how far each thread has been dealt with.
func (r *Runtime) saveSeen() {
	if r.SeenPath == "" {
		return
	}
	ids := maps.Clone(r.cursors)
	// A script that has the floor has to be found again after a restart, or its
	// answers would be taken for questions.
	for thread, id := range r.flows {
		if time.Now().Before(r.muted[thread]) {
			ids[thread] = min(ids[thread], id-1)
		}
	}
	if r.saved != nil && maps.Equal(ids, r.saved) {
		return
	}
	if err := client.SaveSeen(r.SeenPath, ids); err != nil {
		r.logf("catch up: save: %v", err)
		return
	}
	r.saved = ids
}

// catchUp deals with what arrived while the bot was away. False means an answer
// is still owed.
func (r *Runtime) catchUp() bool {
	restart := r.resuming
	gaps := map[string][]missedMsg{}
	for threadID, entry := range r.keys {
		if msgs := r.missed(threadID, entry.key, r.cursors[threadID]); len(msgs) > 0 {
			gaps[threadID] = msgs
		}
	}
	if len(gaps) > 0 && r.Charters {
		// Whose chats with their own bots these are (setCharterHomes).
		if key, err := r.instanceKey(); err == nil {
			_, _ = r.listCharters(key)
		}
	}
	chosen, all := r.toAnswer(gaps, time.Now()), true
	for threadID, msgs := range gaps {
		for _, m := range msgs {
			if !r.catch(threadID, m, chosen[m.id], restart) {
				all = false
				break // from here, next time
			}
		}
	}
	if len(r.keys) > 0 && all {
		r.resuming = false
	}
	r.saveSeen()
	return all
}

// missed reads a thread's recent messages, oldest first, if there's one newer
// than after. The older ones come too.
func (r *Runtime) missed(threadID string, key []byte, after int64) []missedMsg {
	type row struct {
		ID        int64  `json:"id"`
		CreatedAt int64  `json:"created_at"`
		Blob      string `json:"blob"`
	}
	read := func(limit int) (rows []row, err error) {
		var ml struct {
			Messages []row `json:"messages"`
		}
		err = r.get(fmt.Sprintf("/api/messages?thread=%s&limit=%d", url.QueryEscape(threadID), limit), &ml)
		return ml.Messages, err
	}
	rows, err := read(1)
	if err == nil && len(rows) > 0 && rows[len(rows)-1].ID > after {
		rows, err = read(catchUpWindow)
	} else {
		rows = nil
	}
	if err != nil {
		r.logf("catch up %s: %v", threadID, err)
		return nil
	}
	out := make([]missedMsg, 0, len(rows))
	for _, w := range rows {
		m := missedMsg{}
		if e2ee.DecryptJSON(key, w.Blob, &m) != nil {
			m = missedMsg{} // unsent, or from before we held the key
		}
		m.received, m.blob = received{id: w.ID, at: time.Unix(w.CreatedAt, 0), late: true}, w.Blob
		out = append(out, m)
	}
	return out
}

// toAnswer picks the messages worth an answer: addressed to the bot, recent, not
// answered yet, and the newest few of those.
func (r *Runtime) toAnswer(gaps map[string][]missedMsg, now time.Time) map[int64]bool {
	var all []missedMsg
	thread := map[int64]string{}
	for threadID, msgs := range gaps {
		answered := answeredIn(msgs, r.Session.Name)
		for _, m := range msgs {
			if m.id <= r.cursors[threadID] || m.Type != "" || m.Name == "" || m.Name == r.Session.Name || r.agents[m.Name] ||
				answered[m.id] || now.Sub(m.at) > catchUpAge || !r.mightAnswer(threadID, m.Text, m.UID) {
				continue
			}
			thread[m.id] = threadID
			all = append(all, m)
		}
	}
	slices.SortFunc(all, func(a, b missedMsg) int { return int(b.id - a.id) })
	chosen, per := map[int64]bool{}, map[string]int{}
	for _, m := range all {
		if len(chosen) < catchUpTotal && per[thread[m.id]] < catchUpThread {
			chosen[m.id] = true
			per[thread[m.id]]++
		}
	}
	return chosen
}

func answeredIn(msgs []missedMsg, name string) map[int64]bool {
	out := map[int64]bool{}
	for _, m := range msgs {
		if m.Answers != 0 && (name == "" || m.Name == name) {
			out[m.Answers] = true
		}
	}
	return out
}

// mightAnswer is triggered without asking the model, which processMsg still does
// for a bare name.
func (r *Runtime) mightAnswer(threadID, text, uid string) bool {
	if r.keys[threadID].kind == "dm" || r.Watches || r.mention.MatchString(text) {
		return true
	}
	if r.ai == nil {
		return false
	}
	h, ok := r.charterHomeFor(threadID)
	return ok && uid != "" && h.Owner == uid || r.listen == "name" && r.bare.MatchString(text)
}

// catch deals with one message from a gap, in order. False means it's still owed
// an answer.
func (r *Runtime) catch(threadID string, m missedMsg, answer, restart bool) bool {
	old := m.id <= r.cursors[threadID]
	switch m.Type {
	case "flow.state":
		// One from before the stop still has the floor, for as long as it would have.
		if old && restart {
			r.handleTyped(threadID, r.keys[threadID], m.received, m.Type, m.blob)
		}
		answer = true
	case "bot.tick":
		answer = true // however late: a morning summary is still wanted at noon
	case "":
	default:
		// Work somebody's own page asked for and waits on: connecting a service,
		// or something done with one. After a restart there's no telling whether
		// it was done, and doing it twice could be worse than not at all.
		answer = !restart && time.Since(m.at) < catchUpAge
	}
	if old {
		return true
	}
	if answer {
		return r.processMsg(threadID, m.received, m.blob)
	}
	delete(r.unsent, m.id)
	r.cursors[threadID] = m.id
	return true
}

// answered says whether something this bot runs has already posted its answer to
// a message.
func (r *Runtime) answered(threadID string, key []byte, id int64) bool {
	return answeredIn(r.missed(threadID, key, 0), "")[id]
}

// answer posts the reply to a message. False means the space couldn't take it,
// so the message is still owed one.
func (r *Runtime) answer(threadID string, key []byte, m received, rep Reply) bool {
	payload := r.replyPayload(rep)
	if payload == nil {
		return true
	}
	payload["answers"] = m.id
	_, err := r.postText(threadID, key, payload)
	var said *serverError
	if errors.As(err, &said) && said.code == http.StatusTooManyRequests {
		time.Sleep(tooFastPause)
		_, err = r.postText(threadID, key, payload)
	}
	if err == nil {
		delete(r.unsent, m.id)
		return true
	}
	r.logf("send reply: %v", err)
	if said = nil; errors.As(err, &said) && said.code < 500 && said.code != http.StatusTooManyRequests {
		delete(r.unsent, m.id)
		return true // refused, as in a chat that's been closed: asking again won't help
	}
	r.unsent[m.id] = rep
	return false
}

// asOf is a thread as it was when message id was written, with this bot's
// answers next to what they answer. Several questions from one gap would
// otherwise each be answered with all of them in view, and get the same reply.
func asOf(hist []HistoryMsg, id int64) []HistoryMsg {
	place := func(m HistoryMsg) int64 {
		if m.Mine && m.Answers != 0 {
			return m.Answers
		}
		return m.ID
	}
	hist = slices.DeleteFunc(hist, func(m HistoryMsg) bool { return place(m) > id || place(m) == id && m.ID != id })
	slices.SortStableFunc(hist, func(a, b HistoryMsg) int { return int(place(a) - place(b)) })
	return hist
}
