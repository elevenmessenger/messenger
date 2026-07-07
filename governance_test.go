package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"testing"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// TestMemberBotKillSwitch: pausing a bot makes every one of its device tokens
// stop authenticating at once; resuming restores the SAME session (the
// sidecar reconnects, no re-provisioning).
func TestMemberBotKillSwitch(t *testing.T) {
	ts, s := newTestServer(t)
	enableMemberBots(t, ts.URL)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)
	vetAgent(t, s, eleven.Token)
	ownerID, _ := s.db.deviceTokenUser(owner.Token)

	sess, err := bot.SelfProvision(ts.URL, eleven.Token, "Dawn", ownerID)
	if err != nil {
		t.Fatal(err)
	}
	dawnID, _ := s.db.deviceTokenUser(sess.Token)
	if !s.tokenOK(sess.Token) {
		t.Fatal("fresh bot token must authenticate")
	}

	// The admin list shows the bot with its owner.
	req, _ := http.NewRequest("GET", ts.URL+"/api/admin/agents", nil)
	req.Header.Set("Authorization", "Bearer admintok")
	resp, _ := http.DefaultClient.Do(req)
	var list struct {
		Bots    []MemberBot `json:"bots"`
		Enabled bool        `json:"enabled"`
	}
	json.NewDecoder(resp.Body).Decode(&list)
	resp.Body.Close()
	if !list.Enabled || len(list.Bots) != 1 || list.Bots[0].Label != "Dawn" ||
		list.Bots[0].Owner != ownerID || list.Bots[0].Disabled {
		t.Fatalf("admin list: %+v", list)
	}

	// Pause: the token dies everywhere.
	r2 := adminPost(t, ts.URL+"/api/admin/agents/"+dawnID+"/enabled", `{"enabled":false}`)
	r2.Body.Close()
	if r2.StatusCode != http.StatusOK {
		t.Fatalf("pause: %d", r2.StatusCode)
	}
	if s.tokenOK(sess.Token) {
		t.Fatal("paused bot token must not authenticate")
	}
	// And a paused bot can't post (belt-and-braces through the real handler).
	body, _ := json.Marshal(map[string]any{"thread_id": "x", "blob": "y"})
	pr, _ := http.Post(ts.URL+"/api/messages?token="+sess.Token, "application/json", bytes.NewReader(body))
	pr.Body.Close()
	if pr.StatusCode != http.StatusForbidden {
		t.Fatalf("paused post: want 403, got %d", pr.StatusCode)
	}

	// Resume: same token works again.
	r3 := adminPost(t, ts.URL+"/api/admin/agents/"+dawnID+"/enabled", `{"enabled":true}`)
	r3.Body.Close()
	if !s.tokenOK(sess.Token) {
		t.Fatal("resumed bot token must authenticate again")
	}

	// The kill switch is bots-only: a person can't be disabled through it.
	r4 := adminPost(t, ts.URL+"/api/admin/agents/"+ownerID+"/enabled", `{"enabled":false}`)
	r4.Body.Close()
	if r4.StatusCode != http.StatusNotFound {
		t.Fatalf("disable person: want 404, got %d", r4.StatusCode)
	}
}

// TestWriteRateLimit pins the write throttle: a burst beyond the bucket 429s
// on both POST /api/messages and POST /api/schedule, and another member's
// bucket is unaffected.
func TestWriteRateLimit(t *testing.T) {
	origBurst, origRefill := writeBurst, writeRefillPerSec
	writeBurst, writeRefillPerSec = 5, 0.001 // tiny bucket, effectively no refill
	t.Cleanup(func() { writeBurst, writeRefillPerSec = origBurst, origRefill })

	ts, s := newTestServer(t)
	a := provisionNamed(t, ts.URL, "A", false)
	b := provisionNamed(t, ts.URL, "B", false)
	threadID, threadKey := createThreadKind(t, ts.URL, s, "dm", a, b)

	post := func(sess *bot.Session) int {
		blob, _ := e2ee.EncryptJSON(threadKey, map[string]any{"name": sess.Name, "text": "hi"})
		body, _ := json.Marshal(map[string]any{"thread_id": threadID, "blob": blob})
		resp, err := http.Post(ts.URL+"/api/messages?token="+sess.Token, "application/json", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		return resp.StatusCode
	}
	// createThreadKind spent nothing (threads aren't rate-limited); 5 posts
	// pass, the 6th trips.
	for i := 0; i < 5; i++ {
		if code := post(a); code != http.StatusOK {
			t.Fatalf("post %d: %d", i, code)
		}
	}
	if code := post(a); code != http.StatusTooManyRequests {
		t.Fatalf("burst post: want 429, got %d", code)
	}
	// B's bucket is its own.
	if code := post(b); code != http.StatusOK {
		t.Fatalf("other member throttled: %d", code)
	}
	// Schedules share the throttle.
	blob, _ := e2ee.EncryptJSON(threadKey, map[string]any{"type": "bot.tick"})
	schedBody, _ := json.Marshal(map[string]any{"token": a.Token, "thread_id": threadID,
		"deliver_at": 4102444800, "blob": blob})
	resp, _ := http.Post(ts.URL+"/api/schedule", "application/json", bytes.NewReader(schedBody))
	resp.Body.Close()
	if resp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("schedule past burst: want 429, got %d", resp.StatusCode)
	}
}
