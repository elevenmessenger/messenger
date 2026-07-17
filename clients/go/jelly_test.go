// 🤖 Pins this client against the committed cross-language vector
// (test/interop/seal-vector.json, sealed by the server's crypto.go) and
// drives the thin wrapper over httptest so enrichment is exercised end to
// end without a live server.
package jellyclient

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
)

type vector struct {
	PrivPKCS8 string `json:"privPkcs8"`
	Pub       string `json:"pub"`
	Sealed    string `json:"sealed"`
	Plaintext string `json:"plaintext"`
}

func loadVector(t *testing.T) vector {
	t.Helper()
	raw, err := os.ReadFile("../../test/interop/seal-vector.json")
	if err != nil {
		t.Fatalf("interop vector: %v", err)
	}
	var v vector
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

func TestOpensInteropVector(t *testing.T) {
	v := loadVector(t)
	pt, err := OpenSealed(v.PrivPKCS8, v.Sealed)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(pt, []byte(v.Plaintext)) {
		t.Fatalf("vector plaintext mismatch: got %q want %q", pt, v.Plaintext)
	}
	parsed, err := OpenSealedJSON(v.PrivPKCS8, v.Sealed)
	if err != nil {
		t.Fatal(err)
	}
	m, ok := parsed.(map[string]any)
	if !ok || m["subject"] != "Interop check ✓" {
		t.Fatalf("vector JSON mismatch: %v", parsed)
	}
}

func TestFreshSealRoundTrips(t *testing.T) {
	v := loadVector(t)
	sealed, err := Seal(v.Pub, []byte("fresh from jellyclient"))
	if err != nil {
		t.Fatal(err)
	}
	pt, err := OpenSealed(v.PrivPKCS8, sealed)
	if err != nil || string(pt) != "fresh from jellyclient" {
		t.Fatalf("round trip failed: %v %q", err, pt)
	}
	again, _ := Seal(v.Pub, []byte("fresh from jellyclient"))
	if sealed == again {
		t.Fatal("two seals of the same plaintext must differ (fresh ephemeral key + IV)")
	}
	sealedJSON, err := SealJSON(v.Pub, map[string]string{"text": "internal note"})
	if err != nil {
		t.Fatal(err)
	}
	got, err := OpenSealedJSON(v.PrivPKCS8, sealedJSON)
	if err != nil {
		t.Fatal(err)
	}
	if m, _ := got.(map[string]any); m["text"] != "internal note" {
		t.Fatalf("JSON round trip lost content: %v", got)
	}
}

// TestOpenCrossLanguageSeal is driven by clients/test.sh: the other
// languages seal a fresh blob to the vector's public key and this reference
// implementation must open it. Skipped when run standalone.
func TestOpenCrossLanguageSeal(t *testing.T) {
	sealed := os.Getenv("JELLY_XLANG_SEALED")
	if sealed == "" {
		t.Skip("set JELLY_XLANG_SEALED / JELLY_XLANG_PLAINTEXT (see clients/test.sh)")
	}
	v := loadVector(t)
	pt, err := OpenSealed(v.PrivPKCS8, sealed)
	if err != nil {
		t.Fatal(err)
	}
	if want := os.Getenv("JELLY_XLANG_PLAINTEXT"); string(pt) != want {
		t.Fatalf("cross-language plaintext mismatch: got %q want %q", pt, want)
	}
}

func TestClientDecryptsAPIFields(t *testing.T) {
	v := loadVector(t)
	subj, _ := SealJSON(v.Pub, map[string]string{"subject": "Hammer time"})
	prev, _ := SealJSON(v.Pub, map[string]string{"text": "when do you open on Saturday"})
	name, _ := SealJSON(v.Pub, map[string]string{"name": "Maria Garcia"})
	body, _ := SealJSON(v.Pub, map[string]any{"text": "plain body", "html": "<p>hi</p>"})
	note, _ := SealJSON(v.Pub, map[string]string{"text": "internal note"})

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok-123" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/conversations":
			json.NewEncoder(w).Encode(map[string]any{"conversations": []any{map[string]any{
				"id": 7, "status": "open", "subject_sealed": subj, "preview_sealed": prev,
				"contact": map[string]any{"id": 3, "email": "maria@example.com", "name_sealed": name},
			}}})
		case "/api/conversations/7":
			json.NewEncoder(w).Encode(map[string]any{
				"conversation": map[string]any{"id": 7, "subject_sealed": subj},
				"messages":     []any{map[string]any{"id": 1, "sealed": body}},
				"comments":     []any{map[string]any{"id": 2, "sealed": note}},
				"contacts":     map[string]any{"3": map[string]any{"id": 3, "email": "maria@example.com", "name_sealed": name}},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	c := New(srv.URL, "tok-123", v.PrivPKCS8)
	convs, err := c.Conversations("")
	if err != nil {
		t.Fatal(err)
	}
	if len(convs) != 1 || convs[0]["subject"] != "Hammer time" || convs[0]["preview"] != "when do you open on Saturday" {
		t.Fatalf("listing not decrypted: %v", convs)
	}
	if asMap(convs[0]["contact"])["name"] != "Maria Garcia" {
		t.Fatalf("contact name not decrypted: %v", convs[0]["contact"])
	}

	detail, err := c.Conversation(7)
	if err != nil {
		t.Fatal(err)
	}
	if asMap(detail["conversation"])["subject"] != "Hammer time" {
		t.Fatalf("detail subject not decrypted: %v", detail["conversation"])
	}
	msgs := detail["messages"].([]any)
	if asMap(asMap(msgs[0])["body"])["text"] != "plain body" {
		t.Fatalf("message body not decrypted: %v", msgs[0])
	}
	comments := detail["comments"].([]any)
	if asMap(asMap(comments[0])["body"])["text"] != "internal note" {
		t.Fatalf("comment body not decrypted: %v", comments[0])
	}
	contacts := detail["contacts"].(map[string]any)
	if asMap(contacts["3"])["name"] != "Maria Garcia" {
		t.Fatalf("detail contact name not decrypted: %v", contacts["3"])
	}
}
