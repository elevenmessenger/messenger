package messenger

import (
	"context"
	"net/http"
	"testing"
	"time"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// 🤖 The space's bot hands the instance key to a member who shares no thread
// with anyone (internal/bot/keygrant.go): the joiner an "anyone with the link"
// join link let in while no admin was around. It wraps to the key the server
// PUBLISHED for that member, never to anything in the nudge frame.
func TestBotGrantsInstanceKeyOnNudge(t *testing.T) {
	ts, s := newTestServer(t)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	var elevenID string
	if err := s.db.sql.QueryRow("SELECT id FROM users WHERE public_key = ?", eleven.UserPub).Scan(&elevenID); err != nil {
		t.Fatal(err)
	}
	// Vetted (in the Helpers catalogue): the bot sees the whole roster.
	if _, err := s.db.sql.Exec(
		"INSERT OR REPLACE INTO bot_configs(user_id, available_to_members, updated_at) VALUES(?, 1, ?)",
		elevenID, time.Now().Unix()); err != nil {
		t.Fatal(err)
	}
	key, err := e2ee.GenerateKey()
	if err != nil {
		t.Fatal(err)
	}
	keyB64 := e2ee.B64uEncode(key)
	wrapped, err := e2ee.WrapThreadKey(keyB64, eleven.UserPub)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.db.grantInstanceKey(elevenID, wrapped); err != nil {
		t.Fatal(err)
	}

	sam := provisionNamed(t, ts.URL, "Sam", false) // keyed, keyless, in no thread
	var samID string
	if err := s.db.sql.QueryRow("SELECT id FROM users WHERE public_key = ?", sam.UserPub).Scan(&samID); err != nil {
		t.Fatal(err)
	}

	ready := make(chan struct{})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rt := &bot.Runtime{Base: ts.URL, Session: eleven, Ready: func() { close(ready) }, Logf: t.Logf}
	go rt.Run(ctx)
	awaitReady(t, ready)

	resp, err := http.Post(ts.URL+"/api/instance-key/nudge?token="+sam.Token, "application/json", nil)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("nudge: %v %v", err, resp)
	}
	resp.Body.Close()

	waitFor(t, "the bot's grant", func() bool {
		w, _, _ := s.db.instanceKeyFor(samID)
		return w != ""
	})
	got, _, _ := s.db.instanceKeyFor(samID)
	opened, err := e2ee.UnwrapThreadKey(got, sam.UserPriv)
	if err != nil || opened != keyB64 {
		t.Fatalf("the grant should open to the instance key with Sam's own private key: %v", err)
	}
}
