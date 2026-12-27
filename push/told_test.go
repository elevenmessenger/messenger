package main

// 🤖 One "What's new" per note, per phone (told.go), over the real router, a
// real database file and a stand-in for Apple.

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/apns"
)

const otherPhone = "bbbbbbbb"

type toldRig struct {
	t     *testing.T
	path  string
	apple *httptest.Server
	relay *httptest.Server
	db    *DB

	mu     sync.Mutex
	got    []string // "phone|first note|text", what Apple took
	asked  int
	refuse int    // how many more to refuse
	title  string // of the last one
}

func newToldRig(t *testing.T) *toldRig {
	r := &toldRig{t: t, path: filepath.Join(t.TempDir(), "push.db")}
	r.apple = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		var p struct {
			APS struct {
				Alert struct{ Title, Body string }
			}
			Note  string
			Notes json.RawMessage
		}
		b, _ := io.ReadAll(req.Body)
		_ = json.Unmarshal(b, &p)
		time.Sleep(5 * time.Millisecond) // long enough for the others to pile up
		r.mu.Lock()
		defer r.mu.Unlock()
		r.asked++
		if p.Notes != nil {
			t.Error("the list of notes went to Apple")
		}
		if strings.HasSuffix(req.URL.Path, deadDevice) {
			w.WriteHeader(http.StatusGone)
			return
		}
		if r.refuse > 0 {
			r.refuse--
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		r.title = p.APS.Alert.Title
		r.got = append(r.got, strings.TrimPrefix(req.URL.Path, "/3/device/")+"|"+p.Note+"|"+p.APS.Alert.Body)
	}))
	t.Cleanup(r.apple.Close)
	r.start()
	t.Cleanup(r.stop)
	return r
}

func (r *toldRig) start() {
	c, err := apns.New(testKeyPEM(r.t), "KID1234567", "TEAM123456", "com.example.app")
	if err != nil {
		r.t.Fatal(err)
	}
	c.SetHosts(r.apple.URL, r.apple.URL)
	if r.db, err = openDB(r.path); err != nil {
		r.t.Fatal(err)
	}
	s := &Server{db: r.db, apns: c, adminHash: hashToken(testAdmin),
		perInstance: newRateLimiter(1000, 500), global: newRateLimiter(4000, 2000)}
	r.relay = httptest.NewServer(s.handler())
}

func (r *toldRig) stop() { r.relay.Close(); r.db.sql.Close() }

func (r *toldRig) space(label string) string {
	_, tok, err := r.db.mintToken(label)
	if err != nil {
		r.t.Fatal(err)
	}
	return tok
}

// tell is one space's banner about notes, each with its own text.
func tell(phone string, ids ...string) string {
	var notes []apns.Note
	var texts []string
	for _, id := range ids {
		notes = append(notes, apns.Note{ID: id, Text: "about " + id})
		texts = append(texts, "about "+id)
	}
	b, _ := json.Marshal(map[string]any{"device_token": phone, "changelog": true, "title": "What's new in Choir",
		"body": strings.Join(texts, "\n\n"), "kind": "notes", "space": "0011", "note": ids[0], "notes": notes})
	return string(b)
}

func (r *toldRig) send(space, body string) int {
	req, _ := http.NewRequest("POST", r.relay.URL+"/api/push", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+space)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		r.t.Error(err)
		return 0
	}
	resp.Body.Close()
	return resp.StatusCode
}

// all sends every body at the same moment, each from a space of its own, and
// counts the answers.
func (r *toldRig) all(bodies ...string) map[int]int {
	spaces := make([]string, len(bodies))
	for i := range bodies {
		spaces[i] = r.space("s")
	}
	answers, start := make([]int, len(bodies)), make(chan struct{})
	var wg sync.WaitGroup
	for i := range bodies {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			answers[i] = r.send(spaces[i], bodies[i])
		}()
	}
	close(start)
	wg.Wait()
	counts := map[int]int{}
	for _, a := range answers {
		counts[a]++
	}
	return counts
}

func (r *toldRig) want(why string, want ...string) {
	r.t.Helper()
	r.mu.Lock()
	defer r.mu.Unlock()
	slices.Sort(r.got)
	slices.Sort(want)
	if !slices.Equal(r.got, want) {
		r.t.Fatalf("%s: got %q, want %q", why, r.got, want)
	}
	r.got = nil
}

func many(n int, body string) []string { return slices.Repeat([]string{body}, n) }

func TestToldManySpacesAtOnce(t *testing.T) {
	r := newToldRig(t)
	if a := r.all(many(25, tell(liveDevice, "n1"))...); a[200] != 25 {
		t.Fatalf("answers: %v, want 25 of 200", a)
	}
	r.want("25 spaces, one phone", liveDevice+"|n1|about n1")

	r.all(append(many(25, tell(liveDevice, "n2")), many(25, tell(otherPhone, "n2"))...)...)
	r.want("two phones", liveDevice+"|n2|about n2", otherPhone+"|n2|about n2")

	// The same token in capitals is the same phone.
	r.all(tell(strings.ToUpper(liveDevice), "n2"))
	r.want("capitals")
}

func TestToldAppleRefuses(t *testing.T) {
	r := newToldRig(t)
	r.refuse = 3
	if a := r.all(many(25, tell(liveDevice, "n1"))...); a[502] != 3 || a[200] != 22 {
		t.Fatalf("answers: %v, want three of 502 and the rest 200", a)
	}
	r.want("the first three refused", liveDevice+"|n1|about n1")

	r.refuse = 100
	r.all(many(5, tell(liveDevice, "n2"))...)
	r.want("all refused")
	r.refuse = 0
	r.all(tell(liveDevice, "n2"))
	r.want("a later space still tells it", liveDevice+"|n2|about n2")

	// A dead token is dead for every space, so each prunes its own.
	if a := r.all(many(5, tell(deadDevice, "n1"))...); a[410] != 5 {
		t.Fatalf("a dead token: %v, want 410 for all five", a)
	}
}

func TestToldRestart(t *testing.T) {
	r := newToldRig(t)
	r.all(many(5, tell(liveDevice, "n1"))...)
	r.want("before", liveDevice+"|n1|about n1")
	r.refuse = 1
	r.all(tell(liveDevice, "n2")) // it stops before Apple has taken n2
	r.stop()
	r.start()
	r.all(many(5, tell(liveDevice, "n1"))...)
	r.want("told before the restart")
	r.all(many(5, tell(liveDevice, "n2"))...)
	r.want("not told before the restart", liveDevice+"|n2|about n2")
}

func TestToldSpaceThatIsBehind(t *testing.T) {
	r := newToldRig(t)
	r.all(tell(liveDevice, "n3"))
	r.want("up to date", liveDevice+"|n3|about n3")

	r.all(tell(liveDevice, "n1", "n2", "n3"))
	r.want("behind: only what's new to the phone", liveDevice+"|n1|about n1\n\nabout n2")
	r.all(tell(liveDevice, "n1", "n2", "n3"))
	r.want("another one behind")

	// The first note is known, and there's more after it.
	r.all(tell(liveDevice, "n3", "n4"))
	r.want("known first", liveDevice+"|n4|about n4")

	// Different lists at the same moment: every note once, whoever is first.
	r.all(slices.Repeat([]string{tell(liveDevice, "n5", "n6", "n7"), tell(liveDevice, "n7"), tell(liveDevice, "n6", "n7")}, 8)...)
	r.mu.Lock()
	said := strings.Join(r.got, "\n")
	r.got = nil
	r.mu.Unlock()
	for _, n := range []string{"n5", "n6", "n7"} {
		if c := strings.Count(said, "about "+n); c != 1 {
			t.Fatalf("%s told %d times:\n%s", n, c, said)
		}
	}
}

func TestToldOnlyReleaseNotes(t *testing.T) {
	r := newToldRig(t)
	banner := func(fields string) string {
		return `{"device_token":"` + liveDevice + `",` + fields + `}`
	}
	for _, b := range []string{
		banner(`"changelog":true,"title":"T","body":"b","kind":"report"`),
		banner(`"changelog":true,"title":"T","body":"b","kind":"join"`),
		banner(`"changelog":true,"title":"T","body":"b","kind":"release","note":"n1","notes":[{"id":"n1","text":"x"}]`),
		banner(`"changelog":true,"title":"What's new in T","body":"b"`), // an older space
		banner(`"changelog":true,"title":"What's new in T","body":"b","kind":"notes"`),
		banner(`"thread":"t","blob":"c2VhbGVk","id":7,"at":8`),
		banner(`"approval":true`),
	} {
		if a := r.all(b, b, b); a[200] != 3 {
			t.Fatalf("%s: %v", b, a)
		}
		if r.mu.Lock(); len(r.got) != 3 {
			t.Fatalf("%s: %d sent, want 3", b, len(r.got))
		}
		r.got = nil
		r.mu.Unlock()
	}

	// A space that says only its first note may be telling of more: always sent.
	old := banner(`"changelog":true,"title":"T","body":"b","kind":"notes","note":"n1"`)
	r.all(old, old)
	r.want("no list", liveDevice+"|n1|b", liveDevice+"|n1|b")
	r.all(tell(liveDevice, "n1"))
	r.want("but its first note has been told")
}

func TestToldKeepsNothingToRead(t *testing.T) {
	r := newToldRig(t)
	r.send(r.space("choir.example.com"), tell(liveDevice, "2026-12-27-a-note"))
	r.send(r.space("rowing.example.com"), tell(liveDevice, "2026-12-27-a-note"))
	r.want("told", liveDevice+"|2026-12-27-a-note|about 2026-12-27-a-note")

	var hash string
	var expires int64
	if err := r.db.sql.QueryRow(`SELECT hash, expires FROM told_notes`).Scan(&hash, &expires); err != nil {
		t.Fatal(err)
	}
	if len(hash) != 64 || expires%(24*60*60) != 0 {
		t.Fatalf("hash %q, expires %d: want a hash and a whole day", hash, expires)
	}
	_, _ = r.db.sql.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
	b, err := os.ReadFile(r.path)
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{liveDevice, "a-note"} {
		if strings.Contains(string(b), s) {
			t.Fatalf("%q is in the database", s)
		}
	}

	// Past its day it goes, with the next one written.
	r.db.setTold(otherPhone, []apns.Note{{ID: "later"}}, time.Unix(expires, 0))
	var n int
	_ = r.db.sql.QueryRow(`SELECT count(*) FROM told_notes WHERE hash = ?`, hash).Scan(&n)
	if n != 0 {
		t.Fatal("a hash past its day is still there")
	}
}

// One banner for all of someone's spaces names Eleven. One per space keeps the
// name that tells them apart.
func TestToldTitle(t *testing.T) {
	r := newToldRig(t)
	space := r.space("s")
	for _, c := range []struct{ why, body, want string }{
		{"told once", tell(liveDevice, "n1"), "What's new in Eleven"},
		{"some of it known", tell(liveDevice, "n1", "n2"), "What's new in Eleven"},
		{"no list", `{"device_token":"` + liveDevice + `","changelog":true,"title":"What's new in Choir","body":"b","kind":"notes","note":"n3"}`, "What's new in Choir"},
		{"an older space", `{"device_token":"` + liveDevice + `","changelog":true,"title":"What's new in Choir","body":"b"}`, "What's new in Choir"},
		{"a report", `{"device_token":"` + liveDevice + `","changelog":true,"title":"New report in Choir","body":"b","kind":"report"}`, "New report in Choir"},
	} {
		if a := r.send(space, c.body); a != 200 || r.title != c.want {
			t.Errorf("%s: %d, title %q, want %q", c.why, a, r.title, c.want)
		}
	}
}
