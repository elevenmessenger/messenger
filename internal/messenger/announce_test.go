package messenger

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"lchat/internal/apns"
	"lchat/internal/tokens"
)

// changelogClean mirrors web/static/format.js changelogParagraphs — these cases
// are shared with test/format.test.mjs so the two sides can't drift.
func TestChangelogClean(t *testing.T) {
	cases := []struct{ name, in, want string }{
		{"drops the 🤖 authorship marker", "🤖 Unread dots now sync across your devices.", "Unread dots now sync across your devices."},
		{"drops a person marker", "👨 Hand-written note.", "Hand-written note."},
		{
			"collapses hard wraps but keeps paragraph breaks",
			"🤖 Your space can now keep itself up\nto date. Admins get a new\nUpdates section.\n\nUpdates take seconds.",
			"Your space can now keep itself up to date. Admins get a new Updates section.\n\nUpdates take seconds.",
		},
		{"no marker passes through", "Plain note, no marker.", "Plain note, no marker."},
		{"blank collapses to empty", "   ", ""},
	}
	for _, c := range cases {
		if got := changelogClean(c.in); got != c.want {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}
}

func TestAnnounceChangelog(t *testing.T) {
	_, s := newTestServer(t)
	if len(s.changelog) < 2 {
		t.Fatal("embedded changelog unexpectedly small")
	}

	// First run: no watermark → baseline silently, announce nothing.
	fresh, sent := s.announceChangelog()
	if fresh != 0 || sent != 0 {
		t.Fatalf("first run should baseline: fresh=%d sent=%d", fresh, sent)
	}
	raw, ok, _ := s.db.getConfig(changelogAnnouncedKey)
	if !ok {
		t.Fatal("baseline did not write the watermark")
	}
	var ids []string
	if err := json.Unmarshal([]byte(raw), &ids); err != nil || len(ids) != len(s.changelog) {
		t.Fatalf("watermark should hold every entry id: %d != %d (%v)", len(ids), len(s.changelog), err)
	}

	// Steady state: nothing new → nothing announced.
	if fresh, _ = s.announceChangelog(); fresh != 0 {
		t.Fatalf("no new entries but fresh=%d", fresh)
	}

	// A "deploy": the stored watermark misses the two newest entries (as if this
	// binary shipped them). They announce, and the watermark catches up.
	trimmed, _ := json.Marshal(ids[:len(ids)-2])
	if err := s.db.setConfig(changelogAnnouncedKey, string(trimmed)); err != nil {
		t.Fatal(err)
	}
	fresh, sent = s.announceChangelog()
	if fresh != 2 {
		t.Fatalf("expected 2 fresh entries, got %d", fresh)
	}
	if sent != 0 { // no push subscriptions in the test DB
		t.Fatalf("expected 0 sends without subscriptions, got %d", sent)
	}
	raw, _, _ = s.db.getConfig(changelogAnnouncedKey)
	var after []string
	_ = json.Unmarshal([]byte(raw), &after)
	if len(after) != len(s.changelog) {
		t.Fatalf("watermark should catch up: %d != %d", len(after), len(s.changelog))
	}

	// A corrupt watermark re-baselines rather than announcing the backlog.
	_ = s.db.setConfig(changelogAnnouncedKey, "not-json")
	if fresh, _ = s.announceChangelog(); fresh != 0 {
		t.Fatalf("corrupt watermark should re-baseline, got fresh=%d", fresh)
	}
}

func TestAdminUserIDs(t *testing.T) {
	_, s := newTestServer(t)
	a, _ := s.db.createUser("Ada")
	b, _ := s.db.createUser("Bob")
	if err := s.db.setUserRole(a, "admin"); err != nil {
		t.Fatal(err)
	}
	admins, err := s.db.adminUserIDs()
	if err != nil {
		t.Fatal(err)
	}
	if len(admins) != 1 || admins[0] != a {
		t.Fatalf("want [%s], got %v", a, admins)
	}
	_ = b // stays a member — must not appear
}

// stubAPNs records sendAlert calls so apnsAnnounce's admin filtering is
// observable without any network.
type stubAPNs struct {
	mu     sync.Mutex
	alerts []string // "apnsToken|title|body"
	last   apns.Alert
}

func (s *stubAPNs) send(string, bool, string, string, int64, int64) error { return nil }
func (s *stubAPNs) sendAlert(deviceToken string, _ bool, a apns.Alert) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.alerts = append(s.alerts, deviceToken+"|"+a.Title+"|"+a.Body)
	s.last = a
	return nil
}

func TestAPNsAnnounceReachesOnlyAdmins(t *testing.T) {
	_, s := newTestServer(t)
	stub := &stubAPNs{}
	s.apns = stub

	adminTok := mintDeviceToken(t, s.db, "Ada")
	memberTok := mintDeviceToken(t, s.db, "Bob")
	adminUID, _ := s.db.deviceTokenUser(adminTok)
	if err := s.db.setUserRole(adminUID, "admin"); err != nil {
		t.Fatal(err)
	}
	if err := s.db.addAPNsToken(APNsToken{APNsToken: "apns-ada", Token: adminTok}); err != nil {
		t.Fatal(err)
	}
	if err := s.db.addAPNsToken(APNsToken{APNsToken: "apns-bob", Token: memberTok}); err != nil {
		t.Fatal(err)
	}

	sent := s.apnsAnnounce(apns.Alert{Title: "What's new", Body: "Notes.", Kind: apns.KindNotes}, map[string]bool{adminUID: true})
	if sent != 1 {
		t.Fatalf("sent=%d, want 1 (admin only)", sent)
	}
	if len(stub.alerts) != 1 || stub.alerts[0] != "apns-ada|What's new|Notes." {
		t.Fatalf("unexpected alerts: %v", stub.alerts)
	}
	// The phone finds the space by hashing the tokens it holds.
	if want := tokens.Hash(adminTok)[:16]; stub.last.Space != want {
		t.Fatalf("space = %q, want %q", stub.last.Space, want)
	}

	// 🤖 Each kind of banner says which it is, and release notes say where to
	// start reading.
	ids := make([]string, 0, len(s.changelog))
	for _, e := range s.changelog[:len(s.changelog)-2] {
		ids = append(ids, e.ID)
	}
	mark, _ := json.Marshal(ids)
	_ = s.db.setConfig(changelogAnnouncedKey, string(mark))
	s.announceChangelog()
	if stub.last.Title != "What's new in Eleven" {
		t.Fatalf("title %q names something else", stub.last.Title)
	}
	if want := s.changelog[len(s.changelog)-2].ID; stub.last.Kind != apns.KindNotes || stub.last.Note != want {
		t.Fatalf("release notes: kind %q, note %q, want %q", stub.last.Kind, stub.last.Note, want)
	}
	s.pushReportNotice()
	if stub.last.Kind != apns.KindReport || stub.last.Note != "" {
		t.Fatalf("a report: kind %q, note %q", stub.last.Kind, stub.last.Note)
	}
	s.pushJoinNotice()
	if stub.last.Kind != apns.KindJoin {
		t.Fatalf("a request to join: kind %q", stub.last.Kind)
	}
}

// 🤖 What a space tells the relay about release notes: every one in the banner,
// so a phone that knows some of them is told only of the rest (push/told.go).
func TestAnnounceListsItsNotes(t *testing.T) {
	_, s := newTestServer(t)
	var sent []map[string]any
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var m map[string]any
		_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, maxRelayBody)).Decode(&m)
		sent = append(sent, m)
	}))
	defer relay.Close()
	s.apns = relaySender{url: relay.URL, http: relay.Client()}
	tok := mintDeviceToken(t, s.db, "Ada")
	uid, _ := s.db.deviceTokenUser(tok)
	_ = s.db.setUserRole(uid, "admin")
	if err := s.db.addAPNsToken(APNsToken{APNsToken: "aa", Token: tok}); err != nil {
		t.Fatal(err)
	}
	announce := func(entries ...ChangelogEntry) map[string]any {
		t.Helper()
		sent = nil
		_ = s.db.setConfig(changelogAnnouncedKey, `["old"]`)
		s.changelog = entries
		s.announceChangelog()
		if len(sent) != 1 || sent[0]["kind"] != "notes" {
			t.Fatalf("sent %v, want one banner", sent)
		}
		return sent[0]
	}

	m := announce(ChangelogEntry{ID: "old", Text: "Old."}, ChangelogEntry{ID: "a", Text: "🤖 First."}, ChangelogEntry{ID: "b", Text: "Second."})
	got, _ := json.Marshal(m["notes"])
	if want := `[{"id":"a","text":"First."},{"id":"b","text":"Second."}]`; string(got) != want || m["note"] != "a" {
		t.Fatalf("notes %s (first %v), want %s", got, m["note"], want)
	}

	// Asleep for forty notes, each a long one: still listed, and still accepted.
	var many []ChangelogEntry
	for i := range 40 {
		many = append(many, ChangelogEntry{ID: fmt.Sprintf("2026-12-27-a-note-with-a-long-name-%02d", i), Text: strings.Repeat("word ", 300)})
	}
	if l, _ := announce(many...)["notes"].([]any); len(l) != 40 {
		t.Fatalf("%d notes listed, want 40", len(l))
	}
	// Too many to list: the banner goes without, never not at all.
	for i := range 200 {
		many = append(many, ChangelogEntry{ID: fmt.Sprintf("2026-12-28-a-note-with-a-long-name-%03d", i), Text: "Word."})
	}
	if m := announce(many...); m["notes"] != nil || m["body"] == "" {
		t.Fatalf("notes %v, body %q", m["notes"], m["body"])
	}
	// The other banners carry no list.
	sent = nil
	s.pushReportNotice()
	if len(sent) != 1 || sent[0]["notes"] != nil {
		t.Fatalf("a report: %v", sent)
	}
}
