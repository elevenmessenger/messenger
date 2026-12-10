package messenger

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func TestGroupReplyTypes(t *testing.T) {
	ts, srv := newTestServer(t)
	mkUser := func(label string) (tok, uid string) {
		u, err := srv.db.createUser(label)
		if err != nil {
			t.Fatalf("createUser %s: %v", label, err)
		}
		if err := srv.db.createKeyInvite("inv-"+label, u, "wrap", testClaimHash, 0); err != nil {
			t.Fatalf("createKeyInvite %s: %v", label, err)
		}
		tk, ok, err := srv.db.claimKeyInvite("inv-"+label, label, "", testClaimSecret)
		if err != nil || !ok {
			t.Fatalf("claimKeyInvite %s: ok=%v err=%v", label, ok, err)
		}
		if err := srv.db.setUserPublicKey(u, "pub-"+label, ""); err != nil {
			t.Fatalf("setUserPublicKey %s: %v", label, err)
		}
		return tk, u
	}

	adminToken, admin := mkUser("Admin")
	peerToken, peer := mkUser("Peer")
	outsiderToken, outsider := mkUser("Outsider")
	if err := srv.db.setUserRole(admin, "admin"); err != nil {
		t.Fatal(err)
	}
	if err := srv.db.setUserRole(outsider, "admin"); err != nil {
		t.Fatal(err)
	}
	group, err := srv.db.createThread("group", "", []ThreadMemberKey{{UserID: admin, Wrapped: "a"}, {UserID: peer, Wrapped: "p"}})
	if err != nil {
		t.Fatal(err)
	}
	self, err := srv.db.createThread("self", "", []ThreadMemberKey{{UserID: admin, Wrapped: "a"}})
	if err != nil {
		t.Fatal(err)
	}
	read := func(token string) string {
		t.Helper()
		resp, err := http.Get(ts.URL + "/api/threads?token=" + token)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var body struct {
			Threads []Thread `json:"threads"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
			t.Fatal(err)
		}
		for _, thread := range body.Threads {
			if thread.ID == group {
				return thread.ReplyTypes
			}
		}
		t.Fatal("group missing from threads")
		return ""
	}
	if got := read(peerToken); got != "both" {
		t.Fatalf("default %q", got)
	}
	for _, tc := range []struct {
		token, id, mode string
		status          int
	}{
		{peerToken, group, "quote", 403}, {outsiderToken, group, "quote", 403}, {"invalid", group, "quote", 403},
		{adminToken, self, "quote", 400}, {adminToken, group, "invalid", 400}, {adminToken, group, "", 400},
		{adminToken, group, "quote", 200}, {adminToken, group, "thread", 200}, {adminToken, group, "both", 200},
	} {
		before := read(peerToken)
		body, _ := json.Marshal(map[string]string{"token": tc.token, "reply_types": tc.mode})
		resp, err := http.Post(ts.URL+"/api/threads/"+tc.id+"/reply-types", "application/json", strings.NewReader(string(body)))
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != tc.status {
			t.Fatalf("mode %q: status %d want %d", tc.mode, resp.StatusCode, tc.status)
		}
		want := before
		if tc.status == 200 {
			want = tc.mode
		}
		if got := read(peerToken); got != want {
			t.Fatalf("member sees %q want %q", got, want)
		}
	}
}
