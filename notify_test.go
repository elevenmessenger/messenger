package main

import (
	"sync"
	"testing"
	"time"
)

// notifyAPNs records send() calls so the push fan-out is observable without any
// network — the notification half of a posted message.
type notifyAPNs struct {
	mu    sync.Mutex
	blobs []string
}

func (n *notifyAPNs) send(_ string, _ bool, _, blob string, _, _ int64) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.blobs = append(n.blobs, blob)
	return nil
}

func (n *notifyAPNs) sendAlert(string, bool, string, string) error { return nil }

func (n *notifyAPNs) count() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return len(n.blobs)
}

// waitForSends waits (briefly) for the async push goroutine to reach `want`.
// Returns the count it settled on, so a caller can assert either "reached it"
// or "stayed below it".
func waitForSends(n *notifyAPNs, want int) int {
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if got := n.count(); got >= want {
			return got
		}
		time.Sleep(5 * time.Millisecond)
	}
	return n.count()
}

// A message declaring notify:false stores and fans out live, but never buzzes:
// that's how a mini-app keeps its state traffic (a whiteboard stroke) out of
// everyone's notifications. Absent or true keeps today's behaviour, so chat
// messages and clients that predate the flag are untouched.
func TestNotifyFlagGatesPush(t *testing.T) {
	ts, srv := newTestServer(t)
	stub := &notifyAPNs{}
	srv.apns = stub

	tokA, uidA, _ := joinedMember(t, srv, "Alice")
	tokB, uidB, _ := joinedMember(t, srv, "Bob")
	if err := srv.db.addAPNsToken(APNsToken{APNsToken: "apns-bob", Token: tokB}); err != nil {
		t.Fatal(err)
	}

	code, out := modPost(t, ts.URL+"/api/threads", dmBody(tokA, uidA, uidB))
	if code != 200 {
		t.Fatalf("create dm: %d", code)
	}
	tid := out["thread_id"].(string)

	post := func(blob, notify string) {
		t.Helper()
		body := `{"thread_id":"` + tid + `","blob":"` + blob + `"` + notify + `}`
		if code, _ := modPost(t, ts.URL+"/api/messages?token="+tokA, body); code != 200 {
			t.Fatalf("post %s: %d", blob, code)
		}
	}

	// No flag at all — a chat message, or any client that predates the flag.
	post("chat-blob", "")
	if got := waitForSends(stub, 1); got != 1 {
		t.Fatalf("a message with no notify flag should push once, got %d", got)
	}

	// Explicitly silent: stored and broadcast, but no push.
	post("stroke-blob", `,"notify":false`)
	if got := waitForSends(stub, 2); got != 1 {
		t.Fatalf("notify:false should not push, got %d sends", got)
	}

	// Explicitly notifying.
	post("remind-blob", `,"notify":true`)
	if got := waitForSends(stub, 2); got != 2 {
		t.Fatalf("notify:true should push, got %d sends", got)
	}

	// The silenced message is still in the log — silence is about the buzz,
	// never about delivery.
	msgs, err := srv.db.messagesAfter(tid, 0, 50)
	if err != nil {
		t.Fatal(err)
	}
	if len(msgs) != 3 {
		t.Fatalf("want 3 stored messages, got %d", len(msgs))
	}
}

// wantsPush is the one place the absent-means-notify default lives.
func TestWantsPushDefault(t *testing.T) {
	yes, no := true, false
	if !wantsPush(nil) {
		t.Error("absent notify must default to notifying")
	}
	if !wantsPush(&yes) {
		t.Error("notify:true must notify")
	}
	if wantsPush(&no) {
		t.Error("notify:false must not notify")
	}
}
