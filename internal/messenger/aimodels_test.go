package messenger

import (
	"net/http"
	"strings"
	"testing"
)

// A sidecar's "ai" declaration carries its provider's model catalog, and the
// admin settings hand it to the console's picker. Junk is refused, and a
// declaration without one leaves the last catalog in place.
func TestBotDeclaresItsModelCatalog(t *testing.T) {
	ts, srv := newTestServer(t)
	uid, _ := srv.db.createUser("Eleven")
	srv.db.createKeyInvite("inv-m", uid, "", testClaimHash, 0)
	tok, _, _ := srv.db.claimKeyInvite("inv-m", "Eleven", "", testClaimSecret)
	srv.db.setUserPublicKey(uid, "pub-eleven", "")
	srv.db.setUserAgent(uid)

	declare := func(body string) int {
		r, err := http.Post(ts.URL+"/api/bot-config", "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		r.Body.Close()
		return r.StatusCode
	}
	settings := func() map[string]any {
		var out map[string]any
		decodeJSON(t, adminGet(t, ts.URL+"/api/admin/settings"), &out)
		return out
	}

	if got := settings()["ai_models"]; got != nil {
		t.Fatalf("no catalog before any sidecar reports one, got %v", got)
	}
	tensorx := `{"provider":"TensorX","default":"z-ai/glm-5.3","models":[{"id":"z-ai/glm-5.3","label":"GLM 5.3, balanced"}]}`
	if s := declare(`{"token":"` + tok + `","kind":"ai","models":` + tensorx + `}`); s != http.StatusOK {
		t.Fatalf("declare with catalog: %d", s)
	}
	cat, _ := settings()["ai_models"].(map[string]any)
	if cat["provider"] != "TensorX" || cat["default"] != "z-ai/glm-5.3" {
		t.Fatalf("catalog = %v", cat)
	}

	for name, models := range map[string]string{
		"default not listed": `{"provider":"X","default":"b","models":[{"id":"a","label":"A"}]}`,
		"empty list":         `{"provider":"X","default":"a","models":[]}`,
		"empty id":           `{"provider":"X","default":"a","models":[{"id":"a","label":"A"},{"id":"","label":"B"}]}`,
		"overlong label":     `{"provider":"X","default":"a","models":[{"id":"a","label":"` + strings.Repeat("x", 81) + `"}]}`,
	} {
		if s := declare(`{"token":"` + tok + `","kind":"ai","models":` + models + `}`); s != http.StatusBadRequest {
			t.Errorf("%s: want 400, got %d", name, s)
		}
	}
	// An older sidecar's bare declaration keeps the reported catalog.
	if s := declare(`{"token":"` + tok + `","kind":"bot"}`); s != http.StatusOK {
		t.Fatalf("bare declare: %d", s)
	}
	if cat, _ := settings()["ai_models"].(map[string]any); cat["provider"] != "TensorX" {
		t.Fatalf("catalog lost on a bare declare: %v", cat)
	}
}
