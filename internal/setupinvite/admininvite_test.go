package setupinvite

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// 🤖 fakeSpace answers the two admin calls `admin-invite add` makes and keeps
// what it was told.
func fakeSpace(t *testing.T, users string) (base string, got *[]map[string]any) {
	t.Helper()
	got = &[]map[string]any{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer the-token" {
			http.Error(w, `{"error":"admin auth required"}`, http.StatusUnauthorized)
			return
		}
		switch r.Method + " " + r.URL.Path {
		case "GET /api/admin/users":
			io.WriteString(w, `{"users":[`+users+`]}`)
		case "POST /api/admin/key-invites":
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			*got = append(*got, body)
			io.WriteString(w, `{"ok":true}`)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	return srv.URL, got
}

func TestAddAdminInvite(t *testing.T) {
	secret, id, hash, err := newSecret()
	if err != nil {
		t.Fatal(err)
	}
	const member, admin = `{"role":"member"}`, `{"role":"admin"}`
	for _, c := range []struct{ name, users, token, id, hash, want string }{
		{"no admin yet", member + "," + member, "the-token", id, hash, ""},
		{"has an admin", member + "," + admin, "the-token", id, hash, errHasAdmin.Error()},
		{"nobody there", "", "the-token", id, hash, "setup link"},
		{"wrong token", member, "another", id, hash, "reading who is an admin"},
		{"the secret as the id", member, "the-token", secret, hash, "invite's id"},
		{"the secret as the hash", member, "the-token", id, secret, "invite's hash"},
		{"nothing given", member, "the-token", "", "", "invite's id"},
	} {
		t.Run(c.name, func(t *testing.T) {
			base, got := fakeSpace(t, c.users)
			err := addAdminInvite(http.DefaultClient, base, c.token, c.id, c.hash)
			if c.want != "" {
				if err == nil || !strings.Contains(err.Error(), c.want) {
					t.Fatalf("got %v, want an error with %q", err, c.want)
				}
				if len(*got) != 0 {
					t.Fatalf("an invite was registered anyway: %v", *got)
				}
				return
			}
			if err != nil || len(*got) != 1 {
				t.Fatalf("err %v, registered %v", err, *got)
			}
			inv := (*got)[0]
			if inv["id"] != id || inv["claim_hash"] != hash || inv["grants_admin"] != true {
				t.Fatalf("registered %v", inv)
			}
			left := time.Until(time.Unix(int64(inv["expires"].(float64)), 0))
			if left < 23*time.Hour || left > 24*time.Hour {
				t.Fatalf("it lasts %v, want a day", left)
			}
			if all, _ := json.Marshal(inv); strings.Contains(string(all), secret) {
				t.Fatal("the space was sent the link's secret")
			}
		})
	}
}
