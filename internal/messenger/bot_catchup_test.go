package messenger

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// What the bot does about messages sent while it wasn't there
// (internal/bot/catchup.go). The bot is a process of its own here, so that a
// stop is a real one: whatever it was in the middle of is lost.

// TestBotProcess isn't a test: it's that process.
func TestBotProcess(t *testing.T) {
	path := os.Getenv("CATCHUP_SESSION")
	if path == "" {
		t.Skip("run by the catch-up tests")
	}
	sess, err := bot.LoadSession(path)
	if err != nil {
		t.Fatal(err)
	}
	(&bot.Engine{Base: os.Getenv("CATCHUP_BASE"), Session: sess, SessionPath: path, Recipe: bot.DefaultRecipe(),
		AIKey: os.Getenv("CATCHUP_KEY"), Charters: os.Getenv("CATCHUP_CHARTERS") != "",
		Ready: func() { fmt.Println("\nBOT READY") }, Logf: func(f string, a ...any) { fmt.Fprintf(os.Stderr, f+"\n", a...) }}).Run(context.Background())
}

// botRig is a space, somebody in it, and a bot that can be stopped and started.
type botRig struct {
	t             *testing.T
	ts            *httptest.Server
	s             *Server
	owner, eleven *bot.Session
	path, key     string
	charters      bool

	mu    sync.Mutex
	cmd   *exec.Cmd
	asked []string // the last thing said to the model, each time it was asked
	// onAsk and onPost, when set, are called before the model answers and after
	// the space has stored what the bot posted.
	onAsk, onPost func()
	refuse        int       // what the space answers to a message, when it won't take one
	log           lockedLog // what its bots have logged

	model, front *httptest.Server
}

func newBotRig(t *testing.T) *botRig {
	t.Parallel()
	b := &botRig{t: t, key: "good", path: t.TempDir() + "/bots.db#eleven"}
	b.ts, b.s = newTestServer(t)
	b.owner, b.eleven = provisionNamed(t, b.ts.URL, "Owner", false), provisionNamed(t, b.ts.URL, "Eleven", true)
	if err := b.eleven.Save(b.path); err != nil {
		t.Fatal(err)
	}
	// The model says back the last thing it was told, so an answer shows what
	// it was an answer to.
	b.model = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Messages []struct {
				Content any `json:"content"`
			} `json:"messages"`
		}
		json.NewDecoder(r.Body).Decode(&req)
		last := fmt.Sprint(req.Messages[len(req.Messages)-1].Content)
		b.mu.Lock()
		b.asked = append(b.asked, last)
		wait := b.onAsk
		b.mu.Unlock()
		if wait != nil {
			wait()
		}
		if !strings.Contains(r.Header.Get("x-api-key")+r.Header.Get("Authorization"), "good") {
			w.WriteHeader(http.StatusUnauthorized)
			io.WriteString(w, `{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}`)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"stop_reason": "end_turn", "content": []map[string]any{{"type": "text", "text": "Answer to: " + last}}})
	}))
	t.Cleanup(b.model.Close)
	base, _ := url.Parse(b.ts.URL)
	proxy := httputil.NewSingleHostReverseProxy(base)
	b.front = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/api/messages" {
			proxy.ServeHTTP(w, r)
			return
		}
		b.mu.Lock()
		refuse, after := b.refuse, b.onPost
		b.mu.Unlock()
		if refuse != 0 {
			w.WriteHeader(refuse)
			return
		}
		if after == nil {
			proxy.ServeHTTP(w, r)
			return
		}
		proxy.ServeHTTP(httptest.NewRecorder(), r)
		after()
	}))
	t.Cleanup(func() {
		b.stop()
		b.front.Close()
		if t.Failed() {
			t.Logf("its bots' log:\n%s", b.log.String())
		}
	})
	return b
}

type lockedLog struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *lockedLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}
func (l *lockedLog) String() string { l.mu.Lock(); defer l.mu.Unlock(); return l.buf.String() }

func (b *botRig) set(f func()) { b.mu.Lock(); defer b.mu.Unlock(); f() }

// start returns once the bot has caught up and is listening.
func (b *botRig) start() {
	b.t.Helper()
	select {
	case <-b.launch():
	case <-time.After(15 * time.Second):
		b.t.Fatal("the bot never got going")
	}
}

// launch starts it, and says when it's ready.
func (b *botRig) launch() <-chan bool {
	b.t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^TestBotProcess$", "-test.v")
	cmd.Env = append(os.Environ(), "CATCHUP_SESSION="+b.path, "CATCHUP_BASE="+b.front.URL, "CATCHUP_KEY="+b.key,
		"ANTHROPIC_BASE_URL="+b.model.URL, "LCHAT_BOT_MIN_EVERY=1s")
	if b.charters {
		cmd.Env = append(cmd.Env, "CATCHUP_CHARTERS=1")
	}
	cmd.Stderr = &b.log
	out, err := cmd.StdoutPipe()
	if err != nil {
		b.t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		b.t.Fatal(err)
	}
	b.set(func() { b.cmd = cmd })
	ready := make(chan bool, 1)
	go func() {
		for sc := bufio.NewScanner(out); sc.Scan(); {
			if sc.Text() == "BOT READY" {
				ready <- true
			}
		}
		ready <- false
	}()
	return ready
}

// stop is what the platform does to it.
func (b *botRig) stop() {
	b.mu.Lock()
	cmd := b.cmd
	b.cmd = nil
	b.mu.Unlock()
	if cmd != nil {
		cmd.Process.Signal(syscall.SIGTERM)
		cmd.Wait()
	}
}

func (b *botRig) chat(kind string) (string, []byte) {
	return createThreadKind(b.t, b.ts.URL, b.s, kind, b.owner, b.eleven)
}

func (b *botRig) say(thread string, key []byte, text string) {
	postAs(b.t, b.ts.URL, b.owner, thread, key, text)
}

func (b *botRig) said(thread string, key []byte) (out []string) {
	for _, r := range botReplies(b.t, b.s, thread, key, "Eleven") {
		out = append(out, r.Text)
	}
	return out
}

func (b *botRig) want(what, thread string, key []byte, want ...string) {
	b.t.Helper()
	waitFor(b.t, what, func() bool { return len(b.said(thread, key)) >= len(want) })
	if got := b.said(thread, key); !slices.Equal(got, want) {
		b.t.Fatalf("%s: said %q, want %q", what, got, want)
	}
}

const re = "Answer to: Owner: "

func TestBotAnswersWhatItMissedOnce(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	group, gk := b.chat("group")
	b.say(dm, dk, "before it ever ran")
	b.start()
	b.say(dm, dk, "while it's here")
	b.want("live", dm, dk, re+"while it's here")
	b.stop()

	b.say(dm, dk, "first")
	b.say(dm, dk, "second")
	b.say(group, gk, "not for the bot")
	b.say(group, gk, "@Eleven third")
	b.say(group, gk, "nor this")
	b.start()
	b.want("the DM", dm, dk, re+"while it's here", re+"first", re+"second")
	b.want("the group", group, gk, re+"@Eleven third")
	b.stop()

	// Again, with nothing new: nothing's said, and the model isn't asked.
	b.set(func() { b.asked = nil })
	b.start()
	b.say(dm, dk, "fourth")
	b.want("only the new one", dm, dk, re+"while it's here", re+"first", re+"second", re+"fourth")
	if len(b.asked) != 1 || len(b.said(group, gk)) != 1 {
		t.Fatalf("asked %q, and said %q in the group", b.asked, b.said(group, gk))
	}
	b.stop()

	// What it keeps is ids, and nothing that was said.
	raw, err := exec.Command("sqlite3", strings.TrimSuffix(b.path, "#eleven"), "SELECT ids FROM seen").Output()
	if err != nil {
		t.Skip("no sqlite3 to look with")
	}
	ids := map[string]int64{}
	if err := json.Unmarshal(raw, &ids); err != nil || ids[dm] == 0 || ids[group] == 0 {
		t.Fatalf("kept %s (%v)", raw, err)
	}
}

// The stop comes while the reply is being written, in a live chat and again
// while catching up.
func TestBotStoppedWhileWritingAReply(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	b.start()
	asked, gone := make(chan bool, 4), make(chan bool)
	b.set(func() { b.onAsk = func() { asked <- true; <-gone } })
	b.say(dm, dk, "a long question")
	for range 2 {
		select {
		case <-asked:
		case <-time.After(10 * time.Second):
			t.Fatal("the model wasn't asked")
		}
		b.stop()
		if len(b.said(dm, dk)) != 0 {
			t.Fatal("it was stopped before it could answer")
		}
		b.launch()
	}
	select {
	case <-asked:
	case <-time.After(10 * time.Second):
		t.Fatal("the model wasn't asked again")
	}
	b.set(func() { b.onAsk = nil })
	close(gone)
	b.want("one answer", dm, dk, re+"a long question")
	time.Sleep(300 * time.Millisecond)
	b.want("still one", dm, dk, re+"a long question")
}

// The answer is posted, and the bot is stopped before it can note that.
func TestBotStoppedBetweenPostingAndSaving(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	b.start()
	b.set(func() { b.onPost = b.stop })
	b.say(dm, dk, "just once")
	b.want("posted", dm, dk, re+"just once")
	waitFor(t, "stopped", func() bool { b.mu.Lock(); defer b.mu.Unlock(); return b.cmd == nil })
	b.set(func() { b.onPost = nil })
	b.start()
	b.say(dm, dk, "next")
	b.want("not twice", dm, dk, re+"just once", re+"next")
}

// asks waits until the model has been asked n times, and checks it's no more.
func (b *botRig) asks(n int) {
	b.t.Helper()
	count := func() int { b.mu.Lock(); defer b.mu.Unlock(); return len(b.asked) }
	waitFor(b.t, fmt.Sprintf("asked %d times", n), func() bool { return count() >= n })
	if got := count(); got != n {
		b.t.Fatalf("the model was asked %d times, want %d", got, n)
	}
}

// The space can't take an answer for a while, and the socket stays up. It's
// posted once it can be, before the answer to whatever was said next, and it
// isn't written again.
func TestBotAnswersOnceTheSpaceIsBack(t *testing.T) {
	for _, code := range []int{http.StatusBadGateway, http.StatusTooManyRequests} {
		t.Run(http.StatusText(code), func(t *testing.T) {
			b := newBotRig(t)
			dm, dk := b.chat("dm")
			b.start()
			b.set(func() { b.refuse = code })
			b.say(dm, dk, "first?")
			b.asks(1)
			time.Sleep(2500 * time.Millisecond) // long enough to have tried again
			b.asks(1)
			b.set(func() { b.refuse = 0 })
			b.say(dm, dk, "second?")
			b.want("both", dm, dk, re+"first?", re+"second?")
			b.asks(2)
			b.stop()
			b.start()
			b.say(dm, dk, "third?")
			b.want("once each", dm, dk, re+"first?", re+"second?", re+"third?")
			b.asks(3)
			if log := b.log.String(); code >= 500 && !strings.Contains(log, "server 502") || strings.Contains(log, b.eleven.Token) {
				t.Error("the log should say it was refused, without its token")
			}
		})
	}
}

// Still owed when it's stopped, too.
func TestBotStoppedWhileTheSpaceIsAway(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	b.start()
	b.set(func() { b.refuse = http.StatusBadGateway })
	b.say(dm, dk, "are you there?")
	b.asks(1)
	time.Sleep(300 * time.Millisecond)
	b.stop()
	b.set(func() { b.refuse = 0 })
	b.start()
	b.want("answered", dm, dk, re+"are you there?")
}

// An answer is stored, and the space's "yes" never gets back to the bot.
func TestBotPostsOnceWhenTheReplyIsLost(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	b.start()
	b.set(func() { b.onPost = func() {} })
	b.say(dm, dk, "first?")
	b.want("posted", dm, dk, re+"first?")
	b.set(func() { b.onPost = nil })
	b.say(dm, dk, "second?")
	b.want("once each", dm, dk, re+"first?", re+"second?")
	time.Sleep(1500 * time.Millisecond)
	b.want("still once each", dm, dk, re+"first?", re+"second?")
	b.asks(2)
}

// More arrives while it's catching up than the space will hold for it, so it's
// cut off, and has to catch up again.
func TestBotIsCutOffWhileCatchingUp(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	group, gk := b.chat("group")
	uid, _ := b.s.db.deviceTokenUser(b.owner.Token)
	if _, err := b.s.db.sql.Exec("UPDATE users SET role = 'admin' WHERE id = ?", uid); err != nil { // no limit on how fast they write
		t.Fatal(err)
	}
	b.start()
	b.stop()
	asked, gone := make(chan bool, 8), make(chan bool)
	b.set(func() { b.onAsk = func() { asked <- true; <-gone } })
	b.say(dm, dk, "first?")
	b.launch()
	<-asked
	long := strings.Repeat("x", 40_000)
	for i := range 120 {
		b.say(group, gk, fmt.Sprint(i, long))
	}
	b.say(dm, dk, "second?")
	b.say(group, gk, "@Eleven third?")
	b.set(func() { b.onAsk = nil })
	close(gone)
	for range 100 { // it reconnects, and reads all of that: slow with the race detector
		if len(b.said(dm, dk)) == 2 {
			break
		}
		time.Sleep(200 * time.Millisecond)
	}
	b.want("the DM", dm, dk, re+"first?", re+"second?")
	b.want("the group", group, gk, re+"@Eleven third?")
	b.say(dm, dk, "fourth?")
	b.want("and on", dm, dk, re+"first?", re+"second?", re+"fourth?")
	b.stop()
	if !strings.Contains(b.log.String(), "disconnected") {
		t.Fatal("it was never cut off, so this shows nothing")
	}
}

func TestBotLeavesOldQuestionsAlone(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	b.start()
	b.stop()
	b.say(dm, dk, "yesterday")
	if _, err := b.s.db.sql.Exec("UPDATE messages SET created_at = created_at - 7200"); err != nil {
		t.Fatal(err)
	}
	for i := range 5 {
		b.say(dm, dk, fmt.Sprint("just now ", i))
	}
	b.start()
	b.want("the newest three", dm, dk, re+"just now 2", re+"just now 3", re+"just now 4")
	b.stop()
	b.start()
	b.say(dm, dk, "and now")
	b.want("the others are let go", dm, dk, re+"just now 2", re+"just now 3", re+"just now 4", re+"and now")
}

// A key that doesn't work says nothing, and the first one that does doesn't set
// off answers to what was asked meanwhile.
func TestBotFirstGoodKeySetsNothingOff(t *testing.T) {
	b := newBotRig(t)
	b.key = "bad"
	dm, dk := b.chat("dm")
	b.start()
	b.say(dm, dk, "live, with a bad key")
	waitFor(t, "asked", func() bool { b.mu.Lock(); defer b.mu.Unlock(); return len(b.asked) == 1 })
	b.stop()
	b.say(dm, dk, "in a gap, with a bad key")
	b.start()
	b.stop()
	b.key = "good"
	b.start()
	b.say(dm, dk, "and now?")
	b.want("only that", dm, dk, re+"and now?")
}

// A script that has the floor in a DM keeps it through a restart.
func TestBotKeepsQuietForAScriptItMissed(t *testing.T) {
	b := newBotRig(t)
	dm, dk := b.chat("dm")
	other, ok := b.chat("group")
	b.start()
	postTypedAs(t, b.ts.URL, b.owner, dm, dk, map[string]any{"type": "flow.state", "active": true})
	b.say(other, ok, "@Eleven hello") // answered after the script began, so it's saved
	b.want("elsewhere", other, ok, re+"@Eleven hello")
	b.stop()
	b.say(dm, dk, "Paul") // an answer to the script
	b.start()
	b.say(dm, dk, "Harbour Choir") // and another
	postTypedAs(t, b.ts.URL, b.owner, dm, dk, map[string]any{"type": "flow.state", "active": false})
	b.say(dm, dk, "what can you do?")
	b.want("only the question", dm, dk, re+"what can you do?")
}

// A chat started while it was away is answered. One it was added to isn't, as
// what's there wasn't said to it.
func TestBotChatsItHasNotSeen(t *testing.T) {
	b := newBotRig(t)
	b.chat("group")
	b.start()
	b.stop()
	dm, dk := b.chat("dm")
	b.say(dm, dk, "hello, new here")
	old, ok := b.chat("group")
	b.say(old, ok, "@Eleven said before it was here")
	if _, err := b.s.db.sql.Exec("UPDATE threads SET created_at = created_at - 86400 WHERE id = ?", old); err != nil {
		t.Fatal(err)
	}
	b.start()
	b.want("the new one", dm, dk, re+"hello, new here")
	b.say(old, ok, "@Eleven and after")
	b.want("the older one", old, ok, re+"@Eleven and after")
}

// ---- scheduled bots ----

func (b *botRig) newsBot(every string) (editions func() []string, alarms func() int) {
	t := b.t
	b.charters = true
	uid, _ := b.s.db.deviceTokenUser(b.owner.Token)
	instKey := grantInstanceKey(t, b.ts.URL, b.owner, b.eleven, b.s)
	thread, key := b.chat("group")
	blob, err := e2ee.EncryptJSON(instKey, map[string]any{
		"v": 1, "name": "news", "title": "Morning News", "glyph": "📰", "schedule": map[string]any{"every": every},
		"task": map[string]any{"prompt": "Say the news."}, "thread": thread, "owner": uid,
	})
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]string{"token": b.eleven.Token, "blob": blob, "owner_id": uid})
	req, _ := http.NewRequest(http.MethodPut, b.ts.URL+"/api/member-bots/bot-news", bytes.NewReader(body))
	if resp, err := http.DefaultClient.Do(req); err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("make the bot: %v %v", err, resp)
	}
	return func() (out []string) {
			for _, r := range botReplies(t, b.s, thread, key, "Morning News") {
				out = append(out, r.Text)
			}
			return out
		}, func() (n int) {
			b.s.db.sql.QueryRow("SELECT COUNT(*) FROM scheduled_messages").Scan(&n)
			return n
		}
}

func (b *botRig) alarmGoesOff() {
	b.t.Helper()
	time.Sleep(600 * time.Millisecond) // sooner after the last one, it'd be taken for the same alarm
	if _, err := b.s.db.sql.Exec("UPDATE scheduled_messages SET deliver_at = 1"); err != nil {
		b.t.Fatal(err)
	}
	if n := b.s.sweepDueScheduled(); n != 1 {
		b.t.Fatalf("%d alarms went off, want 1", n)
	}
}

func oneEdition(t *testing.T, editions func() []string, alarms func() int, n int) {
	t.Helper()
	waitFor(t, "the edition", func() bool { return len(editions()) >= n })
	time.Sleep(300 * time.Millisecond)
	if got := editions(); len(got) != n || alarms() != 1 {
		t.Fatalf("%d editions, want %d; %d alarms set, want 1", len(got), n, alarms())
	}
}

func TestScheduledBotCatchesUp(t *testing.T) {
	b := newBotRig(t)
	editions, alarms := b.newsBot("6h")
	b.start()
	waitFor(t, "an alarm", func() bool { return alarms() == 1 })
	b.alarmGoesOff()
	oneEdition(t, editions, alarms, 1)

	// It goes off while the bot is away.
	b.stop()
	b.alarmGoesOff()
	b.start()
	oneEdition(t, editions, alarms, 2)

	// The stop comes halfway through a run, after the next alarm was set.
	asked, gone := make(chan bool, 1), make(chan bool)
	b.set(func() { b.onAsk = func() { asked <- true; <-gone } })
	b.alarmGoesOff()
	select {
	case <-asked:
	case <-time.After(10 * time.Second):
		t.Fatal("it didn't run")
	}
	b.stop()
	b.set(func() { b.onAsk = nil })
	close(gone)
	if len(editions()) != 2 || alarms() != 1 {
		t.Fatalf("stopped halfway: %d editions, %d alarms", len(editions()), alarms())
	}
	b.start()
	oneEdition(t, editions, alarms, 3)

	// And between posting it and noting that.
	b.set(func() { b.onPost = b.stop })
	b.alarmGoesOff()
	waitFor(t, "stopped", func() bool { b.mu.Lock(); defer b.mu.Unlock(); return b.cmd == nil })
	b.set(func() { b.onPost = nil })
	b.start()
	oneEdition(t, editions, alarms, 4)
}
