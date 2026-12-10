package messenger

import (
	"encoding/json"
	"net/http"
	"testing"
)

func TestContributeAccessAndLifecycle(t *testing.T) {
	ts, s := newTestServer(t)
	token, uid, _ := joinedMember(t, s, "Helper")
	other, otherID, _ := joinedMember(t, s, "Other")
	admin, adminID, _ := joinedMember(t, s, "Admin")
	if err := s.db.setUserRole(adminID, "admin"); err != nil {
		t.Fatal(err)
	}
	post := func(path string, body map[string]any, want int) map[string]any {
		t.Helper()
		b, _ := json.Marshal(body)
		code, result := modPost(t, ts.URL+path, string(b))
		if code != want {
			t.Fatalf("%s: want %d got %d: %v", path, want, code, result)
		}
		return result
	}
	get := func(path, token string, want int) map[string]any {
		t.Helper()
		resp, err := http.Get(ts.URL + path + "?token=" + token)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != want {
			t.Fatalf("GET %s: want %d got %d", path, want, resp.StatusCode)
		}
		var out map[string]any
		json.NewDecoder(resp.Body).Decode(&out)
		return out
	}
	get("/api/contribute", "invalid", 403)
	post("/api/admin/contribute", map[string]any{"token": token, "enabled": true, "blob": "config"}, 403)
	offer := map[string]any{"token": token, "blobs": map[string]string{uid: "self", adminID: "admin"}}
	post("/api/contribute", offer, 409)
	post("/api/admin/contribute", map[string]any{"token": admin, "enabled": true, "blob": "config"}, 200)
	post("/api/contribute", map[string]any{"token": token, "blobs": map[string]string{uid: "self", otherID: "leak", adminID: "admin"}}, 400)
	post("/api/contribute", offer, 200)
	post("/api/contribute", offer, 200) // retries replace, never duplicate
	if get("/api/contribute", token, 200)["blob"] != "self" {
		t.Fatal("missing own copy")
	}
	if get("/api/contribute", other, 200)["blob"] != "" {
		t.Fatal("leaked another member's offer")
	}
	get("/api/admin/contribute/offers", other, 403)
	rows := get("/api/admin/contribute/offers", admin, 200)["offers"].([]any)
	if len(rows) != 1 || rows[0].(map[string]any)["blob"] != "admin" {
		t.Fatalf("wrong queue: %v", rows)
	}
	post("/api/admin/contribute/notes", map[string]any{"token": token, "member_id": uid, "blobs": map[string]string{adminID: "notes"}}, 403)
	post("/api/admin/contribute/notes", map[string]any{"token": admin, "member_id": uid, "blobs": map[string]string{uid: "leak"}}, 400)
	post("/api/admin/contribute/notes", map[string]any{"token": admin, "member_id": uid, "blobs": map[string]string{adminID: "notes"}}, 200)
	post("/api/contribute", offer, 200)
	rows = get("/api/admin/contribute/offers", admin, 200)["offers"].([]any)
	if rows[0].(map[string]any)["notes"] != "notes" {
		t.Fatal("member update erased organiser notes")
	}
	post("/api/admin/contribute", map[string]any{"token": admin, "enabled": false, "blob": "config"}, 200)
	post("/api/contribute", offer, 409)
	get("/api/admin/contribute/offers", admin, 200) // disabling preserves the pool
	if err := s.db.setUserRole(adminID, "member"); err != nil {
		t.Fatal(err)
	}
	get("/api/admin/contribute/offers", admin, 403)
}
