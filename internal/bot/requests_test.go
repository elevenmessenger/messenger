package bot

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/e2ee"
)

// When the space can't be reached, or won't have it, a bot says so in its log.
// Its token isn't in there.
func TestTheTokenIsNotLogged(t *testing.T) {
	kp, err := e2ee.GenerateUserKeypair()
	if err != nil {
		t.Fatal(err)
	}
	sess := &Session{Name: "Eleven", Token: "s3cret", UserPub: kp.PublicKey, UserPriv: kp.PrivateKey}
	refusing := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) }))
	defer refusing.Close()
	gone := httptest.NewServer(http.NotFoundHandler())
	gone.Close()
	for name, base := range map[string]string{"a refusal": refusing.URL, "no connection": gone.URL} {
		t.Run(name, func(t *testing.T) {
			var mu sync.Mutex
			var log strings.Builder
			logf := func(f string, a ...any) { mu.Lock(); defer mu.Unlock(); fmt.Fprintf(&log, f+"\n", a...) }

			r := &Runtime{Base: base, Session: sess, Logf: logf}
			ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
			defer cancel()
			r.Run(ctx) // the socket
			key, _ := e2ee.GenerateKey()
			if r.answer("t", key, received{id: 7}, Reply{Text: "hello"}) {
				t.Error("it says that was posted")
			}
			r.newActionLine("t", key, "working")
			r.loadThreads()
			r.loadAgents()
			logf("%v", r.deleteCharter("bot-news"))
			logf("%v", r.unschedule("s1"))
			_, err := r.schedule("t", key, map[string]any{}, time.Now())
			logf("%v", err)

			a := &Announcer{Base: base, Session: sess, StatePath: t.TempDir() + "/state.json", Logf: logf}
			logf("%v", a.Tick())
			var tl any
			logf("%v", a.get("/api/threads", &tl))
			wrapped, _ := e2ee.WrapThreadKey(e2ee.B64uEncode(key), kp.PublicKey)
			logf("%v", a.post("t", wrapped, "news"))

			mu.Lock()
			defer mu.Unlock()
			if strings.Contains(log.String(), "s3cret") || strings.Count(log.String(), "\n") < 10 || strings.Contains(log.String(), "<nil>") {
				t.Errorf("logged:\n%s", log.String())
			}
		})
	}
}
