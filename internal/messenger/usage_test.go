package messenger

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/e2ee"
	"lchat/internal/httpjson"
	"lchat/internal/usage"
)

func postUsage(t *testing.T, base, token string, rows []usage.Row) (int, map[string]any) {
	t.Helper()
	return postUsageReport(t, base, token, "aaaaaaaaaaaaaaaa", rows)
}

func postUsageReport(t *testing.T, base, token, reportID string, rows []usage.Row) (int, map[string]any) {
	t.Helper()
	raw, _ := json.Marshal(map[string]any{"token": token, "report_id": reportID, "rows": rows})
	resp, err := http.Post(base+"/api/bot-usage", "application/json", bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var body map[string]any
	json.NewDecoder(resp.Body).Decode(&body)
	return resp.StatusCode, body
}

// The relay end to end: a bot's report is validated, forwarded to the cloud
// meter with the instance's bearer token, and the cloud's budget state comes
// back to the sidecar untouched.
func TestBotUsageRelay(t *testing.T) {
	ts, s := newTestServer(t)
	agent := provisionNamed(t, ts.URL, "Eleven", true)

	var gotAuth string
	var gotRows []usage.Row
	cloud := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		var body struct {
			Rows []usage.Row `json:"rows"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		gotRows = body.Rows
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "budget": map[string]any{"state": "low"}})
	}))
	defer cloud.Close()
	s.meterURL, s.meterToken = cloud.URL, "meter-tok"

	rows := []usage.Row{
		{Day: "2026-07-14", Model: "claude-sonnet-5", Dimension: "llm_input_tokens", Quantity: 150},
		{Day: "2026-07-14", Dimension: "charter_runs", Quantity: 1},
	}
	code, body := postUsage(t, ts.URL, agent.Token, rows)
	if code != http.StatusOK {
		t.Fatalf("relay: %d %v", code, body)
	}
	if gotAuth != "Bearer meter-tok" {
		t.Fatalf("cloud auth = %q", gotAuth)
	}
	if len(gotRows) != 2 || gotRows[0].Quantity != 150 {
		t.Fatalf("cloud rows = %+v", gotRows)
	}
	if budget, _ := body["budget"].(map[string]any); budget["state"] != "low" {
		t.Fatalf("budget not passed through: %v", body)
	}
}

// Unconfigured (self-hosted / BYO key): accept, drop, and say "unmetered".
func TestBotUsageUnmetered(t *testing.T) {
	ts, _ := newTestServer(t)
	agent := provisionNamed(t, ts.URL, "Eleven", true)
	code, body := postUsage(t, ts.URL, agent.Token, []usage.Row{
		{Day: "2026-07-14", Dimension: "llm_requests", Quantity: 1}})
	if code != http.StatusOK {
		t.Fatalf("unmetered: %d %v", code, body)
	}
	if budget, _ := body["budget"].(map[string]any); budget["state"] != "unmetered" {
		t.Fatalf("want unmetered, got %v", body)
	}
}

// The gate: bots only, and malformed rows never leave the instance.
func TestBotUsageGateAndValidation(t *testing.T) {
	ts, s := newTestServer(t)
	alice := provisionNamed(t, ts.URL, "Alice", false)
	agent := provisionNamed(t, ts.URL, "Eleven", true)
	s.meterURL, s.meterToken = "http://cloud.invalid", "tok" // must never be dialed below

	good := []usage.Row{{Day: "2026-07-14", Dimension: "llm_requests", Quantity: 1}}
	if code, _ := postUsage(t, ts.URL, alice.Token, good); code != http.StatusForbidden {
		t.Fatalf("member token: want 403, got %d", code)
	}
	if code, _ := postUsage(t, ts.URL, "nonsense", good); code != http.StatusForbidden {
		t.Fatalf("stranger: want 403, got %d", code)
	}
	for name, rows := range map[string][]usage.Row{
		"empty":         {},
		"bad day":       {{Day: "yesterday", Dimension: "llm_requests", Quantity: 1}},
		"bad dimension": {{Day: "2026-07-14", Dimension: "plaintext_words", Quantity: 1}},
		"bad quantity":  {{Day: "2026-07-14", Dimension: "llm_requests", Quantity: 0}},
	} {
		if code, _ := postUsage(t, ts.URL, agent.Token, rows); code != http.StatusBadRequest {
			t.Fatalf("%s: want 400, got %d", name, code)
		}
	}
	// A report without a well-formed dedupe id is refused too.
	if code, _ := postUsageReport(t, ts.URL, agent.Token, "not hex!", good); code != http.StatusBadRequest {
		t.Fatal("bad report id: want 400")
	}
}

// A cloud blip is a 502 — the sidecar keeps its counters and retries.
func TestBotUsageCloudDown(t *testing.T) {
	ts, s := newTestServer(t)
	agent := provisionNamed(t, ts.URL, "Eleven", true)
	dead := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	dead.Close() // connection refused from here on
	s.meterURL, s.meterToken = dead.URL, "tok"

	code, _ := postUsage(t, ts.URL, agent.Token, []usage.Row{
		{Day: "2026-07-14", Dimension: "llm_requests", Quantity: 1}})
	if code != http.StatusBadGateway {
		t.Fatalf("cloud down: want 502, got %d", code)
	}
}

func TestMeterSibling(t *testing.T) {
	if got := meterSibling("https://cloud.example/api/usage", "ai-optin"); got != "https://cloud.example/api/ai-optin" {
		t.Fatalf("meterSibling = %q", got)
	}
}

// Flipping AI on in the admin settings asks the provisioner for the sidecar;
// re-sending true (no transition) and flipping off stay silent.
func TestSetSettingsAIFlipSignals(t *testing.T) {
	ts, s := newTestServer(t)
	signals := make(chan struct{}, 8)
	cloud := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/ai-optin" {
			signals <- struct{}{}
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
	}))
	defer cloud.Close()
	s.meterURL, s.meterToken = cloud.URL+"/api/usage", "meter-tok"

	set := func(on bool) {
		t.Helper()
		raw, _ := json.Marshal(map[string]any{"ai_enabled": on})
		req, _ := http.NewRequest("POST", ts.URL+"/api/admin/settings", strings.NewReader(string(raw)))
		req.Header.Set("Authorization", "Bearer admintok")
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("settings: %d", resp.StatusCode)
		}
	}
	waitSignal := func(want bool) {
		t.Helper()
		select {
		case <-signals:
			if !want {
				t.Fatal("unexpected opt-in signal")
			}
		case <-time.After(2 * time.Second):
			if want {
				t.Fatal("no opt-in signal arrived")
			}
		}
	}
	// THE core case: a fresh space's FIRST explicit "yes" signals, even
	// though the implicit default already read as on (the reviewer-caught
	// bug — a was/now comparison against the default swallowed it).
	set(true)
	waitSignal(true)
	// Re-sending true is not new consent; turning off never signals.
	set(true)
	set(false)
	select {
	case <-signals:
		t.Fatal("non-consent writes must not signal")
	case <-time.After(300 * time.Millisecond):
	}
	// Off → on is consent again (the re-enable path re-asks the provisioner).
	set(true)
	waitSignal(true)
}

// 🤖 The space mints its own Eleven invite for the opt-in (Carloku has no
// controld to do it), keeps the bot member only when the provisioner says it
// used the invite, and mints nothing once an Eleven has joined.
func TestSignalAIOptInMintsElevenInvite(t *testing.T) {
	_, s := newTestServer(t)
	var got []string
	used := true
	cloud := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			ElevenInvite string `json:"eleven_invite"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		got = append(got, body.ElevenInvite)
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "invite_used": used})
	}))
	defer cloud.Close()
	s.meterURL, s.meterToken = cloud.URL+"/api/usage", "meter-tok"

	s.signalAIOptIn()
	if len(got) != 1 || got[0] == "" {
		t.Fatalf("no invite sent: %q", got)
	}
	inv, err := e2ee.DeriveInvite(got[0])
	if err != nil {
		t.Fatal(err)
	}
	ki, found, err := s.db.getKeyInvite(inv.ID)
	if err != nil || !found || ki.Used {
		t.Fatalf("the sent invite isn't a live invite here: %v %v", found, err)
	}
	joined, pending, _ := s.db.agentsLabelled("Eleven")
	if joined || len(pending) != 1 || !s.db.isAgent(pending[0]) {
		t.Fatalf("Eleven bot member: joined %v pending %v", joined, pending)
	}

	// Asking again before it joined replaces the pending one; an unused
	// answer removes the new one too, so no ghost Eleven stays behind.
	used = false
	s.signalAIOptIn()
	if _, pending, _ := s.db.agentsLabelled("Eleven"); len(pending) != 0 {
		t.Fatalf("unclaimed Eleven kept: %v", pending)
	}

	// Once an Eleven has joined, the opt-in asks without minting.
	used = true
	s.signalAIOptIn()
	_, pending, _ = s.db.agentsLabelled("Eleven")
	if _, err := s.db.sql.Exec(`INSERT INTO device_tokens(token_hash, user_id, created_at) VALUES('h', ?, 0)`, pending[0]); err != nil {
		t.Fatal(err)
	}
	s.signalAIOptIn()
	if last := got[len(got)-1]; last != "" {
		t.Fatal("minted an invite though Eleven has joined")
	}
	if _, pending, _ := s.db.agentsLabelled("Eleven"); len(pending) != 0 {
		t.Fatalf("pending Elevens: %v", pending)
	}
}
