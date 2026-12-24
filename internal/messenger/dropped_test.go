package messenger

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// 🤖 A page or an app only finds out that a space has signed it out once its
// connection goes, so the space closes it: theirs, all of them, nobody else's.

// closed is whether the space hung up. An open connection has nothing to read,
// so it's asked with a short wait, which leaves it unusable.
func closed(conn *websocket.Conn) bool {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	for {
		if _, _, err := conn.Read(ctx); err != nil {
			return ctx.Err() == nil
		}
	}
}

func TestRemovalClosesTheirConnectionsOnly(t *testing.T) {
	for _, how := range []struct{ name, path, body string }{
		{"removed", "/remove", `{"member":true}`},
		{"banned", "/ban", ""},
	} {
		t.Run(how.name, func(t *testing.T) {
			ts, s := newTestServer(t)
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			admin, adminID, adminChat := joinedMember(t, s, "Admin")
			if err := s.db.setUserRole(adminID, "admin"); err != nil {
				t.Fatal(err)
			}
			laptop, uid, chat := joinedMember(t, s, "Sam")
			phone, err := s.db.createDeviceToken(uid, "")
			if err != nil {
				t.Fatal(err)
			}
			theirs := []*websocket.Conn{dialWS(t, ctx, ts.URL, laptop, chat), dialWS(t, ctx, ts.URL, laptop, chat), dialWS(t, ctx, ts.URL, phone, chat)}
			other := dialWS(t, ctx, ts.URL, admin, adminChat)
			if code, _ := modAdminPost(t, ts.URL+"/api/admin/users/"+uid+how.path, admin, how.body); code != 200 {
				t.Fatalf("%s: %d", how.name, code)
			}
			for i, conn := range theirs {
				if !closed(conn) {
					t.Errorf("connection %d is still open", i)
				}
			}
			if closed(other) {
				t.Error("somebody else's was closed")
			}
			// And it can't be opened again: that's how the page learns why.
			_, res, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(ts.URL, "http")+"/ws?token="+phone, nil)
			if err == nil || res == nil || res.StatusCode != 403 {
				t.Errorf("let back in: %v", err)
			}
		})
	}
}

func TestARefusedRemovalClosesNothing(t *testing.T) {
	ts, s := newTestServer(t)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	tok, uid, chat := joinedMember(t, s, "Sam")
	conn := dialWS(t, ctx, ts.URL, tok, chat)
	// "Cancel invite" on someone who has joined.
	admin, adminID, _ := joinedMember(t, s, "Admin")
	if err := s.db.setUserRole(adminID, "admin"); err != nil {
		t.Fatal(err)
	}
	if code := removeAs(t, ts.URL, uid, admin, `{"member":false}`, nil); code != http.StatusConflict {
		t.Fatalf("cancelling: %d", code)
	}
	if closed(conn) {
		t.Error("they're still a member")
	}
}

func TestSigningOutClosesThatTokensConnections(t *testing.T) {
	r := newOwnRig(t)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	chat, err := r.s.db.createThread("group", "", []ThreadMemberKey{{UserID: r.uid, Wrapped: "wrap"}})
	if err != nil {
		t.Fatal(err)
	}
	mine, elsewhere := r.own(r.list, true), r.own(r.list, false)
	tab, tab2 := dialWS(t, ctx, r.url, mine, chat), dialWS(t, ctx, r.url, mine, chat)
	laptop, phone := dialWS(t, ctx, r.url, elsewhere, chat), dialWS(t, ctx, r.url, r.list, chat)
	r.signOut(mine, false)
	r.signOut(r.list, true) // kept: an iPhone may be using it
	if !closed(tab) || !closed(tab2) {
		t.Error("a tab of the browser that signed out is still open")
	}
	if closed(laptop) || closed(phone) {
		t.Error("another device was closed")
	}
}

// Someone removed between the check at the door and joining the hub: dropUser
// has been and gone, so the second check has to catch it.
func TestRemovedWhileConnecting(t *testing.T) {
	ts, s := newTestServer(t)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	tok, uid, _ := joinedMember(t, s, "Sam")
	// The hub is held up, so the connection waits to be registered.
	held, free := make(chan struct{}), make(chan struct{})
	go func() { s.hub.control <- func() { close(held); <-free } }()
	<-held
	conn, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(ts.URL, "http")+"/ws?token="+tok, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.db.removeUser(uid); err != nil {
		t.Fatal(err)
	}
	close(free)
	if !closed(conn) {
		t.Error("they stayed connected")
	}
}
