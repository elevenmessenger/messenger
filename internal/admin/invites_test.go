package admin

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/homeinvite"
	"lchat/internal/tokens"
)

// testHome answers as home does. The person's name picks the outcome, and
// anyone called Priya has used theirs.
func testHome(t *testing.T) *httptest.Server {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != homeinvite.Path || tokens.Bearer(r) != "send-key" {
			http.Error(w, "no", http.StatusUnauthorized)
			return
		}
		if r.Method == "GET" {
			out := homeinvite.Used{}
			for _, id := range r.URL.Query()["id"] {
				if id == "id-Priya" {
					out.Used = append(out.Used, id)
				}
			}
			_ = json.NewEncoder(w).Encode(out)
			return
		}
		var in homeinvite.Request
		_ = json.NewDecoder(r.Body).Decode(&in)
		refuse := func(status int, why string) {
			w.WriteHeader(status)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": why})
		}
		switch in.Name {
		case "Limit":
			refuse(http.StatusTooManyRequests, homeinvite.ErrDailyLimit)
		case "Bounce":
			refuse(http.StatusBadGateway, homeinvite.ErrNotSent)
		case "Crash":
			http.Error(w, "oops", http.StatusInternalServerError)
		default:
			out := homeinvite.Sent{ID: "id-" + in.Name, Expires: time.Now().AddDate(0, 0, in.Days).Unix()}
			if in.Email == "" {
				out.Link = "https://home.example/s/code#" + in.Name + "-from-" + in.From
			}
			_ = json.NewEncoder(w).Encode(out)
		}
	}))
	t.Cleanup(ts.Close)
	return ts
}

func TestInvitations(t *testing.T) {
	ts, s, key := testAdmin(t)
	d := newDevice(t, ts, s)
	if st, _ := d.post("/api/invitations", map[string]any{"name": "Maya", "days": 14}); st != http.StatusSeeOther {
		t.Fatalf("a stranger invited someone: %d", st)
	}
	d.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"}))
	if _, body := d.get("/invitations"); !strings.Contains(body, "Nobody has been invited yet") {
		t.Fatal("the empty list")
	}
	for _, c := range []struct {
		name, email string
		status      int
		answer      string // the link, or why not
	}{
		{"Maya", "maya@example.com", http.StatusOK, ""},
		{"Priya", "priya@example.com", http.StatusOK, ""},
		{"Tom", "", http.StatusOK, "https://home.example/s/code#Tom-from-Sam"},
		{"Limit", "l@example.com", http.StatusBadGateway, homeinvite.ErrDailyLimit},
		{"Bounce", "b@example.com", http.StatusBadGateway, homeinvite.ErrNotSent},
		{"Crash", "c@example.com", http.StatusBadGateway, "unclear"},
		{"", "x@example.com", http.StatusBadRequest, "name"},
		{"eve@example.com", "x@example.com", http.StatusBadRequest, "name"}, // the address, in the box that's kept
		{"Eve", "eve", http.StatusBadRequest, "email"},
	} {
		st, out := d.post("/api/invitations", map[string]any{"name": c.name, "email": c.email, "days": 5})
		got, _ := out["link"].(string)
		if why, ok := out["error"].(string); ok {
			got = why
		}
		if st != c.status || got != c.answer {
			t.Errorf("%s: %d %v", c.name, st, out)
		}
	}

	_, body := d.get("/invitations")
	for name, status := range map[string]string{"Maya": "Not used yet", "Priya": "Started a space", "Tom": "Not used yet",
		"Limit": "Not sent", "Bounce": "Not sent", "Crash": "May not have been sent"} {
		_, row, _ := strings.Cut(body, `<th scope="row">`+name)
		if row, _, _ = strings.Cut(row, "</tr>"); !strings.Contains(row, status) || !strings.Contains(row, ">Sam<") {
			t.Errorf("%s should read %q: %s", name, status, row)
		}
	}
	if strings.Contains(body, "/s/code") || strings.Contains(body, "Eve") {
		t.Error("the list shows a link, or an invitation that was never asked for")
	}
	if _, body := d.get("/overview"); !strings.Contains(body, "2 invitations expire this week") {
		t.Error("the overview should mention Maya's and Tom's")
	}
	// No address and no link is anywhere in the database.
	var dump string
	if err := s.db.sql.QueryRow(`SELECT group_concat(name || operator || how || state || id) FROM invites`).Scan(&dump); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(dump, "maya@") || strings.Contains(dump, "/s/") {
		t.Errorf("kept too much: %s", dump)
	}

	s.now = func() time.Time { return time.Now().AddDate(0, 0, 5).Add(time.Minute) }
	d2 := newDevice(t, ts, s)
	d2.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com", Expires: time.Now().AddDate(0, 0, 9).Unix()}))
	if _, body := d2.get("/invitations"); strings.Count(body, ">Expired<") != 2 {
		t.Error("Maya's and Tom's have expired; Priya's was used")
	}
	s.inviter.url += "/gone"
	if res, body := d2.get("/invitations"); res.StatusCode != http.StatusOK || !strings.Contains(body, "Couldn’t check which have been used") {
		t.Error("home down: the list still opens and says so")
	}
}

func TestAdminWithoutInvitations(t *testing.T) {
	_, s, key := testAdmin(t)
	s.inviter = nil
	ts := httptest.NewServer(s.handler())
	defer ts.Close()
	d := newDevice(t, ts, s)
	d.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"}))
	if _, body := d.get("/overview"); strings.Contains(body, "nvit") {
		t.Error("it offers what it can't do")
	}
	if res, _ := d.get("/invitations"); res.StatusCode != http.StatusNotFound {
		t.Errorf("invitations: %d", res.StatusCode)
	}
}
