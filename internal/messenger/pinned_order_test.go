package messenger

import (
	"encoding/json"
	"net/http"
	"reflect"
	"strings"
	"testing"
)

func TestPinnedOrder(t *testing.T) {
	ts, srv := newTestServer(t)
	token, uid, first := joinedMember(t, srv, "Alice")
	secondDevice, err := srv.db.createDeviceToken(uid, "Alice’s other device")
	if err != nil {
		t.Fatal(err)
	}
	otherToken, otherUID, other := joinedMember(t, srv, "Bob")
	makeThread := func() string {
		id, err := srv.db.createThread("group", "", []ThreadMemberKey{{UserID: uid, Wrapped: "w"}})
		if err != nil {
			t.Fatal(err)
		}
		return id
	}
	second, third, unpinned := makeThread(), makeThread(), makeThread()
	for _, id := range []string{first, second, third} {
		if err := srv.db.setThreadPinned(uid, id, true); err != nil {
			t.Fatal(err)
		}
	}
	if err := srv.db.setThreadPinned(otherUID, other, true); err != nil {
		t.Fatal(err)
	}
	post := func(tok string, ids []string) int {
		body, _ := json.Marshal(map[string]any{"token": tok, "thread_ids": ids})
		response, err := http.Post(ts.URL+"/api/pinned-order", "application/json", strings.NewReader(string(body)))
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		return response.StatusCode
	}
	check := func(want []string) {
		// Read the wire contract, as a freshly connected device would.
		response, err := http.Get(ts.URL + "/api/threads?token=" + secondDevice)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		var result struct {
			Threads []Thread `json:"threads"`
		}
		if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
			t.Fatal(err)
		}
		got := []string{}
		for _, row := range result.Threads {
			if row.Pinned {
				if row.PinOrder == nil || *row.PinOrder != len(got) {
					t.Fatalf("missing/incorrect rank: %+v", row)
				}
				got = append(got, row.ID)
			}
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("order %v, want %v", got, want)
		}
	}
	if code := post(token, []string{third, first, second}); code != 200 {
		t.Fatalf("save: %d", code)
	}
	check([]string{third, first, second})
	if _, err := srv.db.insertMessage(second, "new activity", "author"); err != nil {
		t.Fatal(err)
	}
	check([]string{third, first, second})
	// A filtered reorder swaps the visible slots and leaves the omitted pin fixed.
	if code := post(token, []string{second, third}); code != 200 {
		t.Fatalf("partial save: %d", code)
	}
	check([]string{second, first, third})
	for _, ids := range [][]string{{first, first}, {first, unpinned}, {first, other}, {first, "missing"}} {
		if code := post(token, ids); code != 409 {
			t.Fatalf("invalid order %v: %d", ids, code)
		}
		check([]string{second, first, third})
	}
	if code := post("invalid", []string{second, first}); code != 403 {
		t.Fatalf("invalid token: %d", code)
	}
	if code := post(otherToken, []string{second, first}); code != 409 {
		t.Fatalf("other account: %d", code)
	}
	if code := post(token, []string{first}); code != 400 {
		t.Fatalf("short order: %d", code)
	}
	if err := srv.db.setThreadPinned(uid, unpinned, true); err != nil {
		t.Fatal(err)
	}
	check([]string{second, first, third, unpinned})
	if err := srv.db.setThreadPinned(uid, first, false); err != nil {
		t.Fatal(err)
	}
	if code := post(token, []string{third, second, unpinned}); code != 200 {
		t.Fatalf("after unpin: %d", code)
	}
	check([]string{third, second, unpinned})
	rows, err := srv.db.threadsForUser(otherUID)
	if err != nil {
		t.Fatal(err)
	}
	for _, row := range rows {
		if row.ID == other && row.PinOrder != nil {
			t.Fatal("other account's ranks changed")
		}
	}
}

func TestPinnedOrderBroadcastIsPrivate(t *testing.T) {
	hub := &Hub{broadcast: make(chan outbound, 1)}
	srv := &Server{hub: hub}
	srv.broadcastPinnedChanged("alice")
	event := <-hub.broadcast
	if len(event.members) != 1 || !event.members["alice"] {
		t.Fatalf("pin order must notify only its owner: %v", event.members)
	}
	if string(event.data) != `{"type":"pinned_changed"}` {
		t.Fatalf("unexpected pin event: %s", event.data)
	}
}
