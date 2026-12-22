package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/homeinvite"
)

// inviteSendServer is home with the admin's door open, three invites a day, and a
// fake SES whose raw requests land on the channel. status is what SES answers.
func inviteSendServer(t *testing.T) (ts *httptest.Server, s *Server, sent chan string, status *int) {
	t.Helper()
	ts, s = newTestServer(t)
	sent, status = make(chan string, 8), new(int)
	*status = http.StatusOK
	fake := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		sent <- string(body)
		w.WriteHeader(*status)
	}))
	t.Cleanup(fake.Close)
	s.mail = &sesMailer{region: "eu-west-1", from: "hello@test", accessKey: "k", secretKey: "s", endpoint: fake.URL}
	s.spaceInvites = testSpaceInviteSigner(t)
	sum := sha256.Sum256([]byte("send-key"))
	s.inviteSend = &inviteSender{keyHash: sum[:], daily: 3}
	return ts, s, sent, status
}

func sendInvite(t *testing.T, url, key string, in homeinvite.Request) (int, homeinvite.Sent, string) {
	t.Helper()
	raw, _ := json.Marshal(in)
	r := do(t, "POST", url+homeinvite.Path, key, nil, raw)
	defer r.Body.Close()
	var out struct {
		homeinvite.Sent
		Error string `json:"error"`
	}
	_ = json.NewDecoder(r.Body).Decode(&out)
	return r.StatusCode, out.Sent, out.Error
}

func TestInviteSendByEmail(t *testing.T) {
	ts, s, sent, _ := inviteSendServer(t)
	s.inviteSend.replyTo = "team@example.com"
	in := homeinvite.Request{Name: "Maya\r\n", Email: "maya@example.com", From: "Sam", Days: 14, Note: "Line one <b>\nline two"}
	code, out, _ := sendInvite(t, ts.URL, "send-key", in)
	if code != http.StatusOK || out.Link != "" || out.ID == "" {
		t.Fatalf("send: %d %+v (the link must not come back when it was emailed)", code, out)
	}
	var mail struct {
		Destination      struct{ ToAddresses []string }
		ReplyToAddresses []string
		Content          struct {
			Simple struct {
				Subject struct{ Data string }
				Body    struct{ Text, Html struct{ Data string } }
			}
		}
	}
	if err := json.Unmarshal([]byte(<-sent), &mail); err != nil {
		t.Fatal(err)
	}
	m := mail.Content.Simple
	if mail.Destination.ToAddresses[0] != "maya@example.com" || m.Subject.Data != "Sam invited you to Eleven" {
		t.Errorf("to %v, subject %q", mail.Destination.ToAddresses, m.Subject.Data)
	}
	if len(mail.ReplyToAddresses) != 1 || mail.ReplyToAddresses[0] != "team@example.com" {
		t.Errorf("replies go to %v", mail.ReplyToAddresses)
	}
	for _, body := range []string{m.Body.Text.Data, m.Body.Html.Data} {
		for _, want := range []string{"Maya, you’re invited to start a space on Eleven", "Sam, from Eleven", "It works for 14 days", s.origin + "/s/", "#Maya"} {
			if !strings.Contains(body, want) {
				t.Errorf("no %q in %s", want, body)
			}
		}
	}
	if !strings.Contains(m.Body.Html.Data, "Line one &lt;b&gt;<br>line two") {
		t.Error("the note should keep its lines and none of its markup")
	}

	// The link in it works, and used is reported only once it has been.
	_, rest, _ := strings.Cut(m.Body.Text.Data, "/s/")
	invite, _, _ := strings.Cut(rest, "#")
	nonce, expires, uses, err := s.spaceInvites.verify(invite, time.Now())
	if err != nil || nonce != out.ID || uses != 1 || expires.Unix() != out.Expires {
		t.Fatalf("the emailed code: %q %d %v", nonce, uses, err)
	}
	used := func() []string {
		t.Helper()
		r := do(t, "GET", ts.URL+homeinvite.Path+"?id="+out.ID+"&id=AAAAAAAAAAAA", "send-key", nil, nil)
		defer r.Body.Close()
		var u homeinvite.Used
		if json.NewDecoder(r.Body).Decode(&u) != nil || r.StatusCode != http.StatusOK {
			t.Fatalf("used: %d", r.StatusCode)
		}
		return u.Used
	}
	if got := used(); len(got) != 0 {
		t.Fatalf("used before anyone opened it: %v", got)
	}
	if why := s.redeemSpaceInviteFor(invite, "some-account"); why != "" {
		t.Fatal(why)
	}
	if got := used(); len(got) != 1 || got[0] != out.ID {
		t.Fatalf("after it was used: %v", got)
	}
}

func TestInviteSendLimitAndRefusals(t *testing.T) {
	ts, s, sent, status := inviteSendServer(t)
	ok := homeinvite.Request{Name: "Maya", From: "Sam", Days: 7}
	for name, change := range map[string]func(*homeinvite.Request){
		"no name":     func(r *homeinvite.Request) { r.Name = " " },
		"no operator": func(r *homeinvite.Request) { r.From = "" },
		"no days":     func(r *homeinvite.Request) { r.Days = 0 },
		"too long":    func(r *homeinvite.Request) { r.Days = homeinvite.MaxDays + 1 },
		"two people":  func(r *homeinvite.Request) { r.Email = "a@example.com, b@example.com" },
		"long note":   func(r *homeinvite.Request) { r.Note = strings.Repeat("é", homeinvite.MaxNote+1) },
	} {
		in := ok
		change(&in)
		if code, _, why := sendInvite(t, ts.URL, "send-key", in); code != http.StatusBadRequest || why != homeinvite.ErrBadRequest {
			t.Errorf("%s: %d %q", name, code, why)
		}
	}
	for _, key := range []string{"", "wrong"} {
		if code, _, _ := sendInvite(t, ts.URL, key, ok); code != http.StatusUnauthorized {
			t.Errorf("key %q: %d", key, code)
		}
	}
	// None of those took a place. A link does, and so does a failed send.
	if code, out, _ := sendInvite(t, ts.URL, "send-key", ok); code != http.StatusOK || !strings.HasSuffix(out.Link, "#Maya") {
		t.Fatalf("a link: %d %+v", code, out)
	}
	*status = http.StatusBadRequest
	mailed := ok
	mailed.Email = "maya@example.com"
	if code, _, why := sendInvite(t, ts.URL, "send-key", mailed); code != http.StatusBadGateway || why != homeinvite.ErrNotSent {
		t.Fatalf("SES refused: %d %q", code, why)
	}
	<-sent
	if code, _, _ := sendInvite(t, ts.URL, "send-key", ok); code != http.StatusOK {
		t.Fatalf("the third: %d", code)
	}
	if code, _, why := sendInvite(t, ts.URL, "send-key", mailed); code != http.StatusTooManyRequests || why != homeinvite.ErrDailyLimit || len(sent) != 0 {
		t.Fatalf("the fourth: %d %q", code, why)
	}
	if free, err := s.takeInvitePlace(time.Now().Add(24 * time.Hour)); !free || err != nil {
		t.Fatalf("tomorrow is a new day: %v %v", free, err)
	}
}

func TestInviteSendSettings(t *testing.T) {
	ts, _ := newTestServer(t)
	if code, _, _ := sendInvite(t, ts.URL, "send-key", homeinvite.Request{}); code != http.StatusNotFound {
		t.Fatalf("unconfigured: %d, want 404", code)
	}
	if is, err := newInviteSender(); is != nil || err != nil {
		t.Fatalf("off: %v %v", is, err)
	}
	sum := sha256.Sum256([]byte("k"))
	t.Setenv(inviteSendKeyEnv, hex.EncodeToString(sum[:]))
	if is, err := newInviteSender(); err != nil || is.daily != inviteDailyDefault {
		t.Fatalf("on: %+v %v", is, err)
	}
	for env, bad := range map[string]string{inviteDailyEnv: "0", inviteReplyEnv: "nobody", inviteSendKeyEnv: "the-key-itself"} {
		t.Setenv(env, bad)
		if _, err := newInviteSender(); err == nil || !strings.Contains(err.Error(), env) {
			t.Errorf("%s=%s: %v", env, bad, err)
		}
		t.Setenv(env, map[string]string{inviteSendKeyEnv: hex.EncodeToString(sum[:])}[env])
	}
}
