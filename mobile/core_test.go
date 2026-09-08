package core

import (
	"bytes"
	"context"
	"encoding/json"
	"github.com/coder/websocket"
	"lchat/internal/e2ee"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestWebCryptoVectors(t *testing.T) {
	raw, err := os.ReadFile("../ios/LChatCore/Tests/LChatCoreTests/Fixtures/thread-key-vector.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct{ PrivPkcs8B64, PubRawB64, WrappedB64, ExpectedThreadKeyB64 string }
	if err = json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	key, err := Unwrap(v.WrappedB64, v.PrivPkcs8B64)
	if err != nil {
		t.Fatal(err)
	}
	if e2ee.B64uEncode(key) != v.ExpectedThreadKeyB64 {
		t.Fatal("web key mismatch")
	}
	for _, plain := range [][]byte{nil, []byte(`{"text":"Hello 👋","replyTo":{"id":1,"snippet":"A"}}`), bytes.Repeat([]byte{7}, 1<<20)} {
		sealed, err := Seal(key, plain)
		if err != nil {
			t.Fatal(err)
		}
		got, err := e2ee.DecryptBytes(key, sealed)
		if err != nil || !bytes.Equal(plain, got) {
			t.Fatal("Go seal incompatible")
		}
		web, err := e2ee.EncryptBytes(key, plain)
		if err != nil {
			t.Fatal(err)
		}
		got, err = Open(key, web)
		if err != nil || !bytes.Equal(plain, got) {
			t.Fatal("Go open incompatible")
		}
		sealed[len(sealed)-1] ^= 1
		if _, err = Open(key, sealed); err == nil {
			t.Fatal("accepted tampering")
		}
	}
	if _, err := Seal(key[:16], nil); err == nil {
		t.Fatal("accepted non-256-bit key")
	}
}
func TestTransportErrorsAndPagination(t *testing.T) {
	token := "test-secret-never-in-errors"
	var query string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("token") != token {
			t.Error("missing authentication")
		}
		query = r.URL.RawQuery
		if r.URL.Path == "/api/messages" {
			w.Write([]byte(`{"messages":[]}`))
			return
		}
		w.WriteHeader(403)
	}))
	defer server.Close()
	tr, err := NewTransport(server.URL, token)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = tr.Messages("a&b", 0, 123, 100); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(query, "thread=a%26b") || !strings.Contains(query, "before=123") {
		t.Fatal("pagination/escaping lost")
	}
	if _, err = tr.Messages("t", 1, 1, 100); err == nil {
		t.Fatal("accepted ambiguous cursor")
	}
	if _, err = tr.request("GET", "/no", nil, nil); err == nil || strings.Contains(err.Error(), token) {
		t.Fatal("status not surfaced safely")
	}
	server.Close()
	if _, err = tr.Messages("t", 0, 0, 100); err == nil || strings.Contains(err.Error(), token) {
		t.Fatal("network failure leaked URL")
	}
}
func TestTransportRejectsCredentialRedirect(t *testing.T) {
	hit := false
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hit = true }))
	defer destination.Close()
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, destination.URL, 307) }))
	defer origin.Close()
	tr, _ := NewTransport(origin.URL, "secret")
	if _, err := tr.PostMessage("t", "ciphertext"); err == nil || hit {
		t.Fatal("followed redirect")
	}
	for _, base := range []string{"https://user:password@example.com", "https://example.com?token=x", "file:///tmp/a", "http://example.com"} {
		if _, err := NewTransport(base, "x"); err == nil {
			t.Fatalf("accepted unsafe origin %s", base)
		}
	}
}

type eventSink struct{ events chan string }

func (s *eventSink) OnEvent(event string) {
	select {
	case s.events <- event:
	default:
	}
}
func waitEvent(t *testing.T, s *eventSink, kind string) string {
	t.Helper()
	deadline := time.After(10 * time.Second)
	for {
		select {
		case raw := <-s.events:
			var f struct{ Type string }
			_ = json.Unmarshal([]byte(raw), &f)
			if f.Type == kind {
				return raw
			}
		case <-deadline:
			t.Fatalf("no %s event", kind)
			return ""
		}
	}
}

// Invoked by TestMobileCoreFullStack in the server module. The outer test owns
// the real router, database and two synthetic identities; no mock protocol.
func TestFullStack(t *testing.T) {
	session := os.Getenv("ELEVEN_TEST_SESSION")
	if session == "" {
		t.Skip("run ./tools/dev test mobile-stack")
	}
	e, err := NewEngine(session)
	if err != nil {
		t.Fatal(err)
	}
	defer e.Stop()
	raw, err := e.Threads()
	if err != nil {
		t.Fatal(err)
	}
	var threads []struct{ ID, Title string }
	_ = json.Unmarshal([]byte(raw), &threads)
	thread := ""
	for _, row := range threads {
		if row.Title == "Mobile test" {
			thread = row.ID
		}
	}
	if thread == "" {
		t.Fatal("shared engine didn't decrypt group title")
	}
	sink := &eventSink{make(chan string, 128)}
	e.Start(sink)
	waitEvent(t, sink, "ready")
	posted, err := e.Send(thread, "Hello from shared Go")
	if err != nil {
		t.Fatal(err)
	}
	var stored struct{ ID int64 }
	if json.Unmarshal([]byte(posted), &stored) != nil || stored.ID == 0 {
		t.Fatal("missing send acknowledgement")
	}
	frame := waitEvent(t, sink, "msg")
	opened, err := e.OpenFrame(frame)
	if err != nil || !strings.Contains(opened, "Hello from shared Go") {
		t.Fatal("live decrypt failed")
	}
	history, err := e.History(thread, 0)
	if err != nil || !strings.Contains(history, "Hello from shared Go") {
		t.Fatal("history failed")
	}
	if err = e.Edit(thread, stored.ID, `{"text":"Edited shared message","replyTo":{"id":1,"snippet":"Keep me"}}`); err != nil {
		t.Fatal(err)
	}
	opened, err = e.OpenFrame(waitEvent(t, sink, "edit"))
	if err != nil || !strings.Contains(opened, "Keep me") {
		t.Fatal("edit lost payload")
	}
	if err = e.Delete(thread, stored.ID); err != nil {
		t.Fatal(err)
	}
	waitEvent(t, sink, "delete")
	history, err = e.History(thread, 0)
	if err != nil || (strings.Contains(history, "Edited shared message") || strings.Contains(history, "unreadable")) {
		t.Fatal("delete did not persist")
	}
	e.Stop()
	if e.transport.Connected() {
		t.Fatal("stop left transport sendable")
	}
	e.Start(sink)
	waitEvent(t, sink, "ready")
	if _, err = e.Send(thread, "After reconnect"); err != nil {
		t.Fatal(err)
	}
	waitEvent(t, sink, "msg")
	attachment := []byte("Private attachment bytes — never plaintext on the wire")
	uploaded, err := e.Upload(thread, "private.txt", "text/plain", attachment)
	if err != nil {
		t.Fatal(err)
	}
	var descriptor struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal([]byte(uploaded), &descriptor)
	downloaded, err := e.Download(thread, descriptor.ID)
	if err != nil || !bytes.Equal(attachment, downloaded) {
		t.Fatal("attachment round trip failed")
	}
	encrypted, err := e.transport.binary("GET", "/api/blob/"+descriptor.ID, nil, nil)
	if err != nil || bytes.Contains(encrypted, attachment) {
		t.Fatal("server received plaintext attachment")
	}
	people, err := e.People()
	if err != nil {
		t.Fatal(err)
	}
	var peers []struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal([]byte(people), &peers)
	if len(peers) == 0 {
		t.Fatal("missing peer")
	}
	created, err := e.CreateChat("group", "Created by shared core", string(mustJSON([]string{peers[0].ID})))
	if err != nil {
		t.Fatal(err)
	}
	var chat struct {
		ID string `json:"thread_id"`
	}
	_ = json.Unmarshal([]byte(created), &chat)
	if chat.ID == "" {
		t.Fatal("create lacked thread id")
	}
	_, err = e.Threads()
	if err != nil {
		t.Fatal(err)
	}
	if _, err = e.Send(chat.ID, "First message in new group"); err != nil {
		t.Fatal(err)
	}
	// Core join exercises the same add-device/fresh-person boundary used on Android.
	link := os.Getenv("ELEVEN_TEST_INVITE")
	joined, err := Join(link, "Android join")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = NewEngine(joined); err != nil {
		t.Fatal("join didn't produce usable session")
	}
}

func TestAutomaticReconnectAndStop(t *testing.T) {
	var connections atomic.Int32
	received := make(chan string, 8)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		if connections.Add(1) == 1 {
			time.Sleep(30 * time.Millisecond)
			conn.Close(websocket.StatusGoingAway, "test reconnect")
			return
		}
		for {
			_, raw, err := conn.Read(context.Background())
			if err != nil {
				return
			}
			received <- string(raw)
		}
	}))
	defer server.Close()
	tr, _ := NewTransport(server.URL, "synthetic")
	sink := &eventSink{make(chan string, 16)}
	tr.Start(sink)
	defer tr.Stop()
	waitEvent(t, sink, "ready")
	waitEvent(t, sink, "disconnected")
	waitEvent(t, sink, "ready")
	if err := tr.Send(`{"type":"active"}`); err != nil {
		t.Fatal(err)
	}
	select {
	case raw := <-received:
		if raw != `{"type":"active"}` {
			t.Fatal("changed frame")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("write after reconnect lost")
	}
	tr.Stop()
	if err := tr.Send(`{"type":"active"}`); err == nil {
		t.Fatal("write accepted after stop")
	}
}
