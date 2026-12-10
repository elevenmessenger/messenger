package messenger

// 🤖 Short invite links (internal/links, the redirector in internal/links,
// docs/short-links.md), pinned to test/invite-links.vectors.json — the same
// file invite.js and LChatCore run.

import (
	"encoding/json"
	"net/http"
	"testing"

	"lchat/internal/links"
)

// /api/group says short_links only when the gate does.
func TestGetGroupShortLinksFlag(t *testing.T) {
	ts, _ := newTestServer(t)
	old := links.InstanceGate
	t.Cleanup(func() { links.InstanceGate = old })
	links.InstanceGate = links.NewGate(func(string) bool { return true })

	get := func(host string) map[string]any {
		req, _ := http.NewRequest("GET", ts.URL+"/api/group", nil)
		req.Host = host
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var out map[string]any
		json.NewDecoder(resp.Body).Decode(&out)
		return out
	}
	if get("cnz.11ch.at")["short_links"] != true {
		t.Fatal("a sqid space on a live apex should say short_links")
	}
	if _, ok := get("chat.example.com")["short_links"]; ok {
		t.Fatal("a custom domain must not say short_links")
	}
}
