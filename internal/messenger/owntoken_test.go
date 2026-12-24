package messenger

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"lchat/internal/tokens"
)

// 🤖 A browser that shares the saved list's token gets one of its own, and
// signing out never cancels the list's (owntoken.go).

type ownRig struct {
	t   *testing.T
	s   *Server
	url string
	uid string
	// list is the token in the member's saved list.
	list string
}

func newOwnRig(t *testing.T) *ownRig {
	ts, s := newTestServer(t)
	uid, err := s.db.createUser("")
	if err != nil {
		t.Fatal(err)
	}
	list, err := s.db.createDeviceToken(uid, "")
	if err != nil {
		t.Fatal(err)
	}
	return &ownRig{t, s, ts.URL, uid, list}
}

func (r *ownRig) post(path, body string) (int, map[string]any) {
	r.t.Helper()
	res, err := http.Post(r.url+path, "application/json", strings.NewReader(body))
	if err != nil {
		r.t.Fatal(err)
	}
	defer res.Body.Close()
	var out map[string]any
	json.NewDecoder(res.Body).Decode(&out)
	return res.StatusCode, out
}

func (r *ownRig) own(from string, used bool) string {
	r.t.Helper()
	b, _ := json.Marshal(map[string]any{"token": from, "used": used})
	code, out := r.post("/api/device/token", string(b))
	tok, _ := out["token"].(string)
	if code != http.StatusOK || tok == "" || tok == from {
		r.t.Fatalf("own token: %d %v", code, out)
	}
	return tok
}

func (r *ownRig) signOut(tok string, saved bool) {
	r.t.Helper()
	b, _ := json.Marshal(map[string]any{"token": tok, "saved": saved})
	if code, _ := r.post("/api/device/signout", string(b)); code != http.StatusOK {
		r.t.Fatalf("sign out: %d", code)
	}
}

func (r *ownRig) wantDevices(caller string, want int) {
	r.t.Helper()
	res, err := http.Get(r.url + "/api/me?token=" + caller)
	if err != nil {
		r.t.Fatal(err)
	}
	defer res.Body.Close()
	var me struct {
		Count  int    `json:"device_count"`
		UserID string `json:"user_id"`
	}
	json.NewDecoder(res.Body).Decode(&me)
	if me.Count != want || me.UserID != r.uid {
		r.t.Fatalf("device_count = %d for %q, want %d for %q", me.Count, me.UserID, want, r.uid)
	}
}

func (r *ownRig) wantValid(what, tok string, want bool) {
	r.t.Helper()
	if got := r.s.tokenOK(tok); got != want {
		r.t.Fatalf("%s: valid = %v, want %v", what, got, want)
	}
}

func TestSigningOutLeavesTheListAndOtherBrowsers(t *testing.T) {
	r := newOwnRig(t)
	first := r.own(r.list, true) // the browser that saved itself to the list
	r.wantDevices(first, 1)      // the list's token isn't a device
	restored := r.own(r.list, false)
	r.wantDevices(first, 2)

	r.signOut(restored, false)
	r.wantValid("the browser that signed out", restored, false)
	r.wantValid("the list's", r.list, true)
	r.wantValid("the other browser", first, true)
	r.wantDevices(first, 1)

	// The last browser goes too, and the list still lets them back in.
	r.signOut(first, false)
	r.wantDevices(r.own(r.list, false), 1)
}

func TestSigningOutOnTheListsTokenKeepsIt(t *testing.T) {
	r := newOwnRig(t)
	r.signOut(r.list, true) // the swap never worked, and the browser says so
	r.wantValid("the list's", r.list, true)

	// A browser from before all this says nothing, but another one has.
	r.signOut(r.list, false)
	r.wantValid("the list's", r.list, true)

	// An ordinary token nobody saved ends as it always did.
	other, _ := r.s.db.createDeviceToken(r.uid, "")
	r.signOut(other, false)
	r.wantValid("an unsaved one", other, false)
}

func TestAnAppOnTheListsTokenCountsAsADevice(t *testing.T) {
	r := newOwnRig(t)
	browser := r.own(r.list, true)
	r.wantDevices(browser, 1)
	r.s.db.tokenSeen(r.list) // an iPhone restored from the list opens the space
	r.wantDevices(browser, 2)
	// Another browser restoring doesn't hide it.
	r.wantDevices(r.own(r.list, false), 3)
}

func TestRestoringOverAndOverDoesntPileUp(t *testing.T) {
	r := newOwnRig(t)
	var first string
	for i := 0; i < maxOwnTokens; i++ {
		if tok := r.own(r.list, false); i == 0 {
			first = tok
		}
	}
	// All in use: refused, and the browser carries on with the list's token.
	body, _ := json.Marshal(map[string]any{"token": r.list})
	if code, _ := r.post("/api/device/token", string(body)); code != http.StatusTooManyRequests {
		t.Fatalf("past the limit: %d", code)
	}
	r.wantValid("the list's", r.list, true)

	// One hasn't been opened for months: it makes room, and nothing else goes.
	old := time.Now().Add(-tokenIdle - time.Hour).Unix()
	if _, err := r.s.db.sql.Exec("UPDATE device_tokens SET last_seen = ? WHERE token_hash = ?", old, tokens.Hash(first)); err != nil {
		t.Fatal(err)
	}
	last := r.own(r.list, false)
	r.wantValid("the idle one", first, false)
	r.wantDevices(last, maxOwnTokens)
}

func TestRemovingAMemberEndsEveryToken(t *testing.T) {
	r := newOwnRig(t)
	own := r.own(r.list, true)
	if err := r.s.db.removeUser(r.uid); err != nil {
		t.Fatal(err)
	}
	r.wantValid("the list's", r.list, false)
	r.wantValid("the browser's", own, false)
	for _, tok := range []string{r.list, own, "nonsense", ""} {
		b, _ := json.Marshal(map[string]any{"token": tok})
		if code, _ := r.post("/api/device/token", string(b)); code != http.StatusForbidden {
			t.Fatalf("a dead token got %d", code)
		}
	}
}

func TestNotAMemberIsOnlySaidWhenItsTrue(t *testing.T) {
	r := newOwnRig(t)
	ask := func(tok string) (int, string) {
		t.Helper()
		res, err := http.Get(r.url + "/api/me?token=" + tok)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		var body struct {
			Error string `json:"error"`
		}
		json.NewDecoder(res.Body).Decode(&body)
		return res.StatusCode, body.Error
	}
	for _, tok := range []string{"", "nonsense"} {
		if code, said := ask(tok); code != http.StatusForbidden || said != "not a member" {
			t.Errorf("token %q: %d %q", tok, code, said)
		}
	}
	r.s.db.sql.Close()
	if code, said := ask(r.list); code != http.StatusServiceUnavailable || said == "not a member" {
		t.Errorf("a read that failed: %d %q", code, said)
	}
}

// "You'll lose your chats for good" is only said when nothing else could hold
// the key, so anything that might counts, even if it hasn't been seen for years.
func TestKeyOnlyHere(t *testing.T) {
	r := newOwnRig(t)
	want := func(what, tok string, want bool) {
		t.Helper()
		if got := r.s.db.keyOnlyHere(r.uid, tok); got != want {
			t.Errorf("%s: only here = %v, want %v", what, got, want)
		}
	}
	want("one browser, never saved", r.list, true)

	other, _ := r.s.db.createDeviceToken(r.uid, "")
	if _, err := r.s.db.sql.Exec("UPDATE device_tokens SET last_seen = 1"); err != nil {
		t.Fatal(err)
	}
	want("another device, not seen for years", r.list, false)
	r.signOut(other, false)
	want("that one signed out", r.list, true)

	// A link for adding a device carries the key until someone opens it.
	if err := r.s.db.createKeyInvite("link", r.uid, "the key, sealed", "h", 0); err != nil {
		t.Fatal(err)
	}
	want("a link they may have kept", r.list, false)
	if _, err := r.s.db.sql.Exec("UPDATE key_invites SET used_at = 1"); err != nil {
		t.Fatal(err)
	}
	want("the link, used up", r.list, true)

	// Saved, by this browser or by one that has gone since.
	own := r.own(r.list, true)
	want("the list has it", own, false)
	want("this is the list's token", r.list, false)

	r.s.db.sql.Close()
	want("the space can't tell", own, false)
}
