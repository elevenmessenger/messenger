package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// fakePostmark points the relay at a capture server for the duration of a
// test and hands the Server a token so relay paths are live.
func fakePostmark(t *testing.T, s *Server) *[]postmarkOutbound {
	t.Helper()
	var captured []postmarkOutbound
	fake := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p postmarkOutbound
		json.NewDecoder(r.Body).Decode(&p)
		captured = append(captured, p)
		w.Write([]byte(`{"MessageID":"x"}`))
	}))
	t.Cleanup(fake.Close)
	old := postmarkAPI
	postmarkAPI = fake.URL
	t.Cleanup(func() { postmarkAPI = old })
	s.postmarkToken = "fake-token"
	return &captured
}

func header(p postmarkOutbound, name string) string {
	for _, h := range p.Headers {
		if h.Name == name {
			return h.Value
		}
	}
	return ""
}

func webhookWithHeaders(t *testing.T, ts *httptest.Server, messageID, from, subject, text string, extra map[string]string) {
	t.Helper()
	headers := fmt.Sprintf(`[{"Name":"Message-ID","Value":"<%s>"}`, messageID)
	for k, v := range extra {
		headers += fmt.Sprintf(`,{"Name":%q,"Value":%q}`, k, v)
	}
	headers += "]"
	payload := fmt.Sprintf(`{
		"FromFull":{"Email":"%s","Name":"Sender Name"},
		"ToFull":[{"Email":"support@acme.test"}],
		"Subject":"%s",
		"MessageID":"pm-%s",
		"Date":"Mon, 2 Jun 2025 09:12:45 +0000",
		"TextBody":"%s",
		"Headers":%s
	}`, from, subject, messageID, text, headers)
	if code := postWebhook(t, ts, payload); code != 200 {
		t.Fatalf("webhook: %d", code)
	}
}

func TestSnoozeAndWake(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("sn1@ext", "", "", "carlos@construccion.test", "Snooze me", "later please"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	until := now() + 3600_000
	resp := postJSON(t, fmt.Sprintf("%s/api/conversations/%d/snooze", ts.URL, convID), tok, map[string]int64{"until": until})
	if resp.StatusCode != 200 {
		t.Fatalf("snooze: %d", resp.StatusCode)
	}
	resp.Body.Close()

	var out struct {
		Conversations []conversationRow `json:"conversations"`
	}
	getJSON(t, ts.URL+"/api/conversations?view=inbox", tok, &out)
	if len(out.Conversations) != 0 {
		t.Fatal("snoozed conversation still in inbox")
	}
	getJSON(t, ts.URL+"/api/conversations?view=snoozed", tok, &out)
	if len(out.Conversations) != 1 || out.Conversations[0].SnoozedUntil != until {
		t.Fatalf("snoozed view: %+v", out.Conversations)
	}

	// Past snoozes must be rejected.
	resp = postJSON(t, fmt.Sprintf("%s/api/conversations/%d/snooze", ts.URL, convID), tok, map[string]int64{"until": now() - 1000})
	if resp.StatusCode != 400 {
		t.Fatalf("past snooze accepted: %d", resp.StatusCode)
	}
	resp.Body.Close()

	// Lapse the snooze and let the waker reopen it.
	s.db.Exec(`UPDATE conversations SET snoozed_until=? WHERE id=?`, now()-1, convID)
	if n := s.wakeSnoozed(); n != 1 {
		t.Fatalf("wakeSnoozed woke %d", n)
	}
	var status string
	s.db.QueryRow(`SELECT status FROM conversations WHERE id=?`, convID).Scan(&status)
	if status != "open" {
		t.Fatalf("after wake: %q", status)
	}
	var kind string
	s.db.QueryRow(`SELECT kind FROM activities WHERE conversation_id=? AND kind='unsnoozed'`, convID).Scan(&kind)
	if kind != "unsnoozed" {
		t.Fatal("wake did not log unsnoozed")
	}

	// A new inbound reply also reopens a snoozed conversation (archived-path
	// behaviour extends to snoozed: it isn't discarded, so it threads).
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/snooze", ts.URL, convID), tok, map[string]int64{"until": now() + 3600_000}).Body.Close()
	postWebhook(t, ts, postmarkPayload("sn2@ext", "sn1@ext", "", "carlos@construccion.test", "Re: Snooze me", "hello again"))
	var convCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 1 {
		t.Fatalf("reply to snoozed did not thread: %d conversations", convCount)
	}
}

func TestComposeNewConversation(t *testing.T) {
	ts, s, tok, priv := newTestServer(t)
	captured := fakePostmark(t, s)

	sealed, _ := sealJSON(s.teamPub(), sealedMessage{Subject: "Outreach", HTML: "<p>Hello!</p>", From: emailAddr{Email: "support@acme.test"}})
	resp := postJSON(t, ts.URL+"/api/conversations", tok, map[string]any{
		"from_address_id": 1,
		"to":              []emailAddr{{Email: "new.lead@example.test", Name: "New Lead"}},
		"subject":         "Outreach",
		"text":            "Hello!",
		"html":            "<p>Hello!</p>",
		"sealed":          sealed,
	})
	if resp.StatusCode != 200 {
		t.Fatalf("compose: %d", resp.StatusCode)
	}
	var res struct {
		ID int64 `json:"id"`
	}
	json.NewDecoder(resp.Body).Decode(&res)
	resp.Body.Close()

	if len(*captured) != 1 || (*captured)[0].To != "New Lead <new.lead@example.test>" {
		t.Fatalf("relay payload: %+v", *captured)
	}
	var subjectSealed string
	s.db.QueryRow(`SELECT subject_sealed FROM conversations WHERE id=?`, res.ID).Scan(&subjectSealed)
	pt, err := openSealed(priv, subjectSealed)
	if err != nil || !strings.Contains(string(pt), "Outreach") {
		t.Fatalf("subject not sealed round-trippable: %v %s", err, pt)
	}
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM contacts WHERE email='new.lead@example.test'`).Scan(&n)
	if n != 1 {
		t.Fatal("outbound recipient did not become a contact")
	}
	// The new conversation appears in Sent and threads a reply back in.
	var out struct {
		Conversations []conversationRow `json:"conversations"`
	}
	getJSON(t, ts.URL+"/api/conversations?view=sent", tok, &out)
	if len(out.Conversations) != 1 {
		t.Fatalf("sent view: %d rows", len(out.Conversations))
	}
	var outboundMsgID string
	s.db.QueryRow(`SELECT message_id FROM messages WHERE conversation_id=?`, res.ID).Scan(&outboundMsgID)
	postWebhook(t, ts, postmarkPayload("cr1@ext", outboundMsgID, "", "new.lead@example.test", "Re: Outreach", "tell me more"))
	var convCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 1 {
		t.Fatal("reply to composed conversation did not thread")
	}
}

func TestDraftsSealedRoundTrip(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("d1@ext", "", "", "carlos@construccion.test", "Draft target", "hi"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	sealed, _ := sealJSON(s.teamPub(), map[string]string{"to": "carlos@construccion.test", "text": "half-written"})
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/draft", ts.URL, convID), tok, map[string]string{"sealed": sealed}).Body.Close()

	var d struct {
		Sealed string `json:"sealed"`
	}
	getJSON(t, fmt.Sprintf("%s/api/conversations/%d/draft", ts.URL, convID), tok, &d)
	if d.Sealed != sealed {
		t.Fatal("draft did not round-trip verbatim")
	}
	if strings.Contains(d.Sealed, "half-written") {
		t.Fatal("draft stored in plaintext")
	}

	// A second member has no draft here — drafts are private per member.
	resp := postJSON(t, ts.URL+"/api/invites", tok, map[string]string{"email": "mike@acme.test"})
	var inv struct {
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&inv)
	resp.Body.Close()
	resp = postJSON(t, ts.URL+"/api/join", "", map[string]string{"token": inv.Token, "name": "Mike", "email": "mike@acme.test"})
	var joined struct {
		MemberToken string `json:"member_token"`
	}
	json.NewDecoder(resp.Body).Decode(&joined)
	resp.Body.Close()
	getJSON(t, fmt.Sprintf("%s/api/conversations/%d/draft", ts.URL, convID), joined.MemberToken, &d)
	if d.Sealed != "" {
		t.Fatal("draft leaked across members")
	}

	// Sending a reply consumes the sender's draft.
	replySealed, _ := sealJSON(s.teamPub(), sealedMessage{HTML: "<p>done</p>"})
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/reply", ts.URL, convID), tok, map[string]any{
		"from_address_id": 1,
		"to":              []emailAddr{{Email: "carlos@construccion.test"}},
		"subject":         "Re: Draft target",
		"html":            "<p>done</p>",
		"sealed":          replySealed,
	}).Body.Close()
	getJSON(t, fmt.Sprintf("%s/api/conversations/%d/draft", ts.URL, convID), tok, &d)
	if d.Sealed != "" {
		t.Fatal("send did not consume the draft")
	}
}

func TestAutoresponder(t *testing.T) {
	ts, s, _, priv := newTestServer(t)
	captured := fakePostmark(t, s)
	s.setConfig("autoresponder_enabled", "1")
	s.setConfig("autoresponder_body", "Thanks — we'll get back to you within a day.")

	webhookWithHeaders(t, ts, "ar1@ext", "diane@probuilders.test", "Broken hinge", "it squeaks", nil)
	if len(*captured) != 1 {
		t.Fatalf("expected 1 autoresponse relay, got %d", len(*captured))
	}
	ar := (*captured)[0]
	if header(ar, "Auto-Submitted") != "auto-replied" || header(ar, "X-Jelly-Autoresponse") != "true" {
		t.Fatalf("autoresponse missing machine-mail headers: %+v", ar.Headers)
	}
	if header(ar, "In-Reply-To") != "<ar1@ext>" {
		t.Fatalf("autoresponse not threaded: %q", header(ar, "In-Reply-To"))
	}
	// Stored sealed, flagged, threaded into the conversation.
	var sealed string
	var auto int
	s.db.QueryRow(`SELECT sealed, autoresponse FROM messages WHERE inbound=0`).Scan(&sealed, &auto)
	if auto != 1 {
		t.Fatal("stored autoresponse not flagged")
	}
	if pt, err := openSealed(priv, sealed); err != nil || !strings.Contains(string(pt), "within a day") {
		t.Fatalf("autoresponse not sealed properly: %v", err)
	}

	// Cooldown: a second fresh conversation from the same contact within 24h
	// gets no second autoresponse.
	webhookWithHeaders(t, ts, "ar2@ext", "diane@probuilders.test", "Another thing", "also this", nil)
	if len(*captured) != 1 {
		t.Fatalf("cooldown violated: %d relays", len(*captured))
	}
	// A reply into the same conversation isn't a new conversation → none.
	webhookWithHeaders(t, ts, "ar3@ext", "richard@maintenance.test", "Re: hi", "reply", map[string]string{"In-Reply-To": "<ar1@ext>"})
	if len(*captured) != 1 {
		t.Fatalf("autoresponded to a threaded reply: %d relays", len(*captured))
	}
	// Auto-submitted mail never gets one (loop breaker).
	webhookWithHeaders(t, ts, "ar4@ext", "noreply@robot.test", "Out of office", "away", map[string]string{"Auto-Submitted": "auto-replied"})
	if len(*captured) != 1 {
		t.Fatalf("autoresponded to auto-submitted mail: %d relays", len(*captured))
	}
}

func TestForwardRule(t *testing.T) {
	ts, s, _, _ := newTestServer(t)
	captured := fakePostmark(t, s)
	res, _ := s.db.Exec(`INSERT INTO rules(description,condition_operator,active,forward_to,created_at)
		VALUES('escalate','all_conditions',1,'boss@elsewhere.test',?)`, now())
	ruleID, _ := res.LastInsertId()
	s.db.Exec(`INSERT INTO rule_conditions(rule_id,criteria_type,criteria_value,match_mode) VALUES(?,?,?,?)`,
		ruleID, "subject_contains", "urgent", "contains")

	webhookWithHeaders(t, ts, "fw1@ext", "carlos@construccion.test", "URGENT: hammer", "help", nil)
	if len(*captured) != 1 {
		t.Fatalf("forward rule relayed %d times", len(*captured))
	}
	fw := (*captured)[0]
	if fw.To != "boss@elsewhere.test" || !strings.HasPrefix(fw.Subject, "Fwd: ") || header(fw, "X-Jelly-Forwarded") != "true" {
		t.Fatalf("forward payload wrong: %+v", fw)
	}
	var kind string
	s.db.QueryRow(`SELECT kind FROM activities WHERE kind='message_auto_forwarded'`).Scan(&kind)
	if kind == "" {
		t.Fatal("forward not logged")
	}

	// A forwarded copy that loops back is never re-forwarded.
	webhookWithHeaders(t, ts, "fw2@ext", "someone@else.test", "URGENT: loop", "loop", map[string]string{"X-Jelly-Forwarded": "true"})
	if len(*captured) != 1 {
		t.Fatalf("forward loop: %d relays", len(*captured))
	}
	// Non-matching mail is not forwarded.
	webhookWithHeaders(t, ts, "fw3@ext", "someone@else.test", "calm question", "hi", nil)
	if len(*captured) != 1 {
		t.Fatalf("forwarded non-matching mail: %d relays", len(*captured))
	}
}

func TestSpamScoringAndBlockedContacts(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)

	// Over-threshold filter score → fresh conversation lands in spam, unthreaded.
	webhookWithHeaders(t, ts, "sp1@ext", "carlos@construccion.test", "Totally legit", "first mail", nil)
	webhookWithHeaders(t, ts, "sp2@ext", "spammy@spam.test", "WIN BIG", "prize inside",
		map[string]string{"X-Spam-Status": "Yes, score=7.5 required=5.0"})
	var status string
	s.db.QueryRow(`SELECT c.status FROM conversations c JOIN messages m ON m.conversation_id=c.id WHERE m.message_id='sp2@ext'`).Scan(&status)
	if status != "spam" {
		t.Fatalf("high score not spammed: %q", status)
	}
	// Under threshold stays open.
	webhookWithHeaders(t, ts, "sp3@ext", "fine@ok.test", "Mild", "hello",
		map[string]string{"X-Spam-Status": "No, score=1.2 required=5.0"})
	s.db.QueryRow(`SELECT c.status FROM conversations c JOIN messages m ON m.conversation_id=c.id WHERE m.message_id='sp3@ext'`).Scan(&status)
	if status != "open" {
		t.Fatalf("low score spammed: %q", status)
	}
	// A spam-scored reply to a real thread must NOT thread into it.
	webhookWithHeaders(t, ts, "sp4@ext", "spammy2@spam.test", "Re: Totally legit", "gotcha",
		map[string]string{"In-Reply-To": "<sp1@ext>", "X-Spam-Status": "Yes, score=9.0"})
	var convCount int
	s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&convCount)
	if convCount != 4 {
		t.Fatalf("spam threaded into a conversation: %d conversations", convCount)
	}

	// Manual spam + block: the sender's next mail goes straight to spam.
	var legitConv int64
	s.db.QueryRow(`SELECT conversation_id FROM messages WHERE message_id='sp1@ext'`).Scan(&legitConv)
	postJSON(t, fmt.Sprintf("%s/api/conversations/%d/status", ts.URL, legitConv), tok,
		map[string]any{"status": "spam", "block_contact": true}).Body.Close()
	var blocked int
	s.db.QueryRow(`SELECT blocked FROM contacts WHERE email='carlos@construccion.test'`).Scan(&blocked)
	if blocked != 1 {
		t.Fatal("manual block did not mark the contact")
	}
	webhookWithHeaders(t, ts, "sp5@ext", "carlos@construccion.test", "One more thing", "please", nil)
	s.db.QueryRow(`SELECT c.status FROM conversations c JOIN messages m ON m.conversation_id=c.id WHERE m.message_id='sp5@ext'`).Scan(&status)
	if status != "spam" {
		t.Fatalf("blocked contact's mail not spammed: %q", status)
	}

	// Settings: threshold is team-tunable and gated to admins.
	resp := postJSON(t, ts.URL+"/api/settings", tok, map[string]any{"spam_threshold": 2.0})
	if resp.StatusCode != 200 {
		t.Fatalf("owner couldn't set settings: %d", resp.StatusCode)
	}
	resp.Body.Close()
	if s.spamThreshold() != 2.0 {
		t.Fatalf("threshold not applied: %v", s.spamThreshold())
	}
	webhookWithHeaders(t, ts, "sp6@ext", "borderline@x.test", "Meh", "hmm",
		map[string]string{"X-Spam-Status": "No, score=3.0"})
	s.db.QueryRow(`SELECT c.status FROM conversations c JOIN messages m ON m.conversation_id=c.id WHERE m.message_id='sp6@ext'`).Scan(&status)
	if status != "spam" {
		t.Fatalf("lowered threshold not honoured: %q", status)
	}
}

func TestUndoSendWindow(t *testing.T) {
	ts, s, tok, _ := newTestServer(t)
	captured := fakePostmark(t, s)
	postWebhook(t, ts, postmarkPayload("u1@ext", "", "", "carlos@construccion.test", "Undo me", "hello"))
	var convID int64
	s.db.QueryRow(`SELECT id FROM conversations`).Scan(&convID)

	sealed, _ := sealJSON(s.teamPub(), sealedMessage{Subject: "Re: Undo me", Text: "oops", From: emailAddr{Email: "support@acme.test"}})
	reply := func(undoMs int64) (pendingID int64) {
		resp := postJSON(t, fmt.Sprintf("%s/api/conversations/%d/reply", ts.URL, convID), tok, map[string]any{
			"from_address_id": 1,
			"to":              []emailAddr{{Email: "carlos@construccion.test"}},
			"subject":         "Re: Undo me",
			"text":            "oops",
			"sealed":          sealed,
			"undo_ms":         undoMs,
		})
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			t.Fatalf("reply: %d", resp.StatusCode)
		}
		var out struct {
			PendingID int64 `json:"pending_id"`
		}
		json.NewDecoder(resp.Body).Decode(&out)
		return out.PendingID
	}
	outboundCount := func() (n int) {
		s.db.QueryRow(`SELECT COUNT(*) FROM messages WHERE inbound=0`).Scan(&n)
		return
	}

	// Cancelled inside the window: never relayed, never stored.
	id := reply(5_000)
	if id == 0 {
		t.Fatal("delayed reply returned no pending_id")
	}
	resp := postJSON(t, fmt.Sprintf("%s/api/pending/%d/unsend", ts.URL, id), tok, map[string]any{})
	if resp.StatusCode != 200 {
		t.Fatalf("unsend: %d", resp.StatusCode)
	}
	resp.Body.Close()
	if len(*captured) != 0 || outboundCount() != 0 {
		t.Fatalf("cancelled send leaked: %d relayed, %d stored", len(*captured), outboundCount())
	}
	// A second unsend of the same id is too late.
	resp = postJSON(t, fmt.Sprintf("%s/api/pending/%d/unsend", ts.URL, id), tok, map[string]any{})
	if resp.StatusCode != http.StatusGone {
		t.Fatalf("re-unsend should be 410, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// Window lapses: the send fires exactly as an immediate one would.
	reply(50)
	deadline := time.Now().Add(5 * time.Second)
	for outboundCount() == 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if len(*captured) != 1 || outboundCount() != 1 {
		t.Fatalf("lapsed window did not send: %d relayed, %d stored", len(*captured), outboundCount())
	}
}

func TestPasswordSignin(t *testing.T) {
	ts, _, tok, _ := newTestServer(t)

	// The browser stores a wrapped blob; the server can only echo it back.
	blob := "AAAA-opaque-ciphertext-BBBB"
	resp := postJSON(t, ts.URL+"/api/profile/password", tok, map[string]string{"wrapped": blob})
	if resp.StatusCode != 200 {
		t.Fatalf("set password: %d", resp.StatusCode)
	}
	resp.Body.Close()

	lookup := func(email string) (int, string) {
		body, _ := json.Marshal(map[string]string{"email": email})
		r, err := http.Post(ts.URL+"/api/signin/password", "application/json", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		defer r.Body.Close()
		var out struct {
			Wrapped string `json:"wrapped"`
		}
		json.NewDecoder(r.Body).Decode(&out)
		return r.StatusCode, out.Wrapped
	}

	if code, wrapped := lookup("sarah@acme.test"); code != 200 || wrapped != blob {
		t.Fatalf("lookup: %d %q", code, wrapped)
	}
	if code, _ := lookup("nobody@nowhere.test"); code != http.StatusNotFound {
		t.Fatalf("unknown email should 404, got %d", code)
	}

	// Clearing turns the sign-in off.
	postJSON(t, ts.URL+"/api/profile/password", tok, map[string]string{"wrapped": ""}).Body.Close()
	if code, _ := lookup("sarah@acme.test"); code != http.StatusNotFound {
		t.Fatalf("cleared password should 404, got %d", code)
	}

	// The lookup is rate-limited per address inside a minute window.
	postJSON(t, ts.URL+"/api/profile/password", tok, map[string]string{"wrapped": blob}).Body.Close()
	tooMany := false
	for i := 0; i < pwWindowMax+2; i++ {
		if code, _ := lookup("sarah@acme.test"); code == http.StatusTooManyRequests {
			tooMany = true
			break
		}
	}
	if !tooMany {
		t.Fatal("lookup never rate-limited")
	}
}

func TestAPITokens(t *testing.T) {
	ts, _, ownerTok, _ := newTestServer(t)

	resp := postJSON(t, ts.URL+"/api/tokens", ownerTok, map[string]string{"name": "reporting"})
	if resp.StatusCode != 200 {
		t.Fatalf("create: %d", resp.StatusCode)
	}
	var made struct {
		ID    int64  `json:"id"`
		Token string `json:"token"`
	}
	json.NewDecoder(resp.Body).Decode(&made)
	resp.Body.Close()
	if made.Token == "" {
		t.Fatal("no token returned")
	}

	// Member-grade access works…
	var out struct {
		Conversations []json.RawMessage `json:"conversations"`
	}
	getJSON(t, ts.URL+"/api/conversations?view=inbox", made.Token, &out)

	// …but the row is kind=api, so pickers can hide it.
	var boot struct {
		Members []struct {
			ID   int64  `json:"id"`
			Kind string `json:"kind"`
		} `json:"members"`
	}
	getJSON(t, ts.URL+"/api/boot", ownerTok, &boot)
	kinds := map[int64]string{}
	for _, m := range boot.Members {
		kinds[m.ID] = m.Kind
	}
	if kinds[made.ID] != "api" {
		t.Fatalf("token member kind = %q", kinds[made.ID])
	}

	// A plain member can't mint tokens.
	if code := postJSONStatus(t, ts.URL+"/api/tokens", made.Token, map[string]string{"name": "sneaky"}); code != http.StatusUnauthorized {
		t.Fatalf("member-grade create should 401, got %d", code)
	}

	// Revocation cuts access immediately.
	req, _ := http.NewRequest("DELETE", ts.URL+"/api/tokens/"+itoa64(made.ID), nil)
	req.Header.Set("Authorization", "Bearer "+ownerTok)
	dresp, err := http.DefaultClient.Do(req)
	if err != nil || dresp.StatusCode != 200 {
		t.Fatalf("revoke: %v %d", err, dresp.StatusCode)
	}
	dresp.Body.Close()
	r2, _ := http.NewRequest("GET", ts.URL+"/api/conversations?view=inbox", nil)
	r2.Header.Set("Authorization", "Bearer "+made.Token)
	got, _ := http.DefaultClient.Do(r2)
	if got.StatusCode != http.StatusUnauthorized {
		t.Fatalf("revoked token still works: %d", got.StatusCode)
	}
	got.Body.Close()
}

func postJSONStatus(t *testing.T, url, token string, body any) int {
	t.Helper()
	resp := postJSON(t, url, token, body)
	defer resp.Body.Close()
	return resp.StatusCode
}

func TestServerKeyMode(t *testing.T) {
	ts, s, tok, priv := newTestServer(t)
	postWebhook(t, ts, postmarkPayload("sk1@ext", "", "", "carlos@construccion.test", "Hammer time", "the portable hammer arrived broken"))
	postWebhook(t, ts, postmarkPayload("sk2@ext", "", "", "ana@construccion.test", "Invoice", "please resend the march invoice"))

	// Sealed posture: no key in boot, no server search.
	var boot struct {
		Team struct {
			Priv string `json:"priv"`
		} `json:"team"`
		ServerKey bool `json:"server_key"`
	}
	getJSON(t, ts.URL+"/api/boot", tok, &boot)
	if boot.Team.Priv != "" || boot.ServerKey {
		t.Fatalf("sealed mode leaked a key: %+v", boot)
	}
	req, _ := http.NewRequest("GET", ts.URL+"/api/search?q=hammer", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, _ := http.DefaultClient.Do(req)
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("sealed-mode search should 404, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// Flip to server-key mode: the same server, now holding the key.
	s.teamPriv = priv
	getJSON(t, ts.URL+"/api/boot", tok, &boot)
	if boot.Team.Priv != b64url(priv) || !boot.ServerKey {
		t.Fatal("server-key mode should hand authenticated members the key")
	}

	search := func(q string) (groups []struct {
		ConversationID int64  `json:"conversation_id"`
		Subject        string `json:"subject"`
		Hits           []struct {
			Match string `json:"match"`
			Who   string `json:"who"`
		} `json:"hits"`
	}) {
		var out struct {
			Groups []struct {
				ConversationID int64  `json:"conversation_id"`
				Subject        string `json:"subject"`
				Hits           []struct {
					Match string `json:"match"`
					Who   string `json:"who"`
				} `json:"hits"`
			} `json:"groups"`
		}
		getJSON(t, ts.URL+"/api/search?q="+q, tok, &out)
		return out.Groups
	}

	// Word-prefix AND over decrypted content, subjects included.
	if g := search("hammer"); len(g) != 1 || g[0].Subject != "Hammer time" || g[0].Hits[0].Match == "" {
		t.Fatalf("hammer search: %+v", g)
	}
	if g := search("marc"); len(g) != 1 || g[0].Subject != "Invoice" {
		t.Fatalf("prefix search: %+v", g)
	}
	if g := search("hammer+invoice"); len(g) != 0 {
		t.Fatalf("AND across conversations should miss: %+v", g)
	}
	if g := search("hammer+broken"); len(g) != 1 {
		t.Fatalf("AND within one message should hit: %+v", g)
	}
	// The cache warms on first search; a repeat still answers correctly.
	if g := search("hammer"); len(g) != 1 {
		t.Fatalf("cached search: %+v", g)
	}
}

// The motivating case for server-key mode: search over thousands of large
// messages, server-side. Logs cold (decrypt everything once) and warm
// (cache) timings; asserts only sane bounds so CI stays calm.
func TestServerSearchScale(t *testing.T) {
	if testing.Short() {
		t.Skip("scale test")
	}
	ts, s, tok, priv := newTestServer(t)
	s.teamPriv = priv

	body := strings.Repeat("quarterly report attached with the usual figures and a long discussion of soil conditions. ", 20) // ~1.8KB
	at := now()
	for i := 0; i < 3000; i++ {
		text := body
		if i == 1500 {
			text += " the xylophone shipment is delayed"
		}
		sealed, _ := sealJSON(s.teamPub(), sealedMessage{Subject: "Report " + itoa(int64(i)), Text: text, From: emailAddr{Email: "a@b.test"}})
		s.db.Exec(`INSERT INTO conversations(subject_sealed,status,created_at) VALUES(?, 'open', ?)`, sealed, at)
		s.db.Exec(`INSERT INTO messages(conversation_id,inbound,message_id,sealed,sent_at,created_at) VALUES(?,1,?,?,?,?)`,
			int64(i+1), "scale-"+itoa(int64(i))+"@ext", sealed, at, at)
	}

	timed := func(q string) (int64, int) {
		start := time.Now()
		var out struct {
			Groups  []struct{ ConversationID int64 } `json:"groups"`
			Scanned int                              `json:"scanned"`
		}
		getJSON(t, ts.URL+"/api/search?q="+q, tok, &out)
		_ = out.Scanned
		return time.Since(start).Milliseconds(), len(out.Groups)
	}

	cold, hits := timed("xylophone")
	if hits != 1 {
		t.Fatalf("needle not found: %d groups", hits)
	}
	warm, _ := timed("xylophone")
	broad, broadHits := timed("soil")
	t.Logf("3000 × ~1.8KB messages: cold %dms, warm %dms, broad match (%d convs) %dms", cold, warm, broadHits, broad)
	if warm > 2000 || cold > 60000 {
		t.Fatalf("server search too slow: cold %dms warm %dms", cold, warm)
	}
}
