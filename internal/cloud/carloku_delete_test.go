package cloud

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/controlapi"
	"lchat/internal/tokens"
)

// 🤖 Deletes on Carloku, against the same fakes as the create tests.

// seedCarlokuSpace puts an old free space on the fake platform: a ledger
// row, a bundle and an instance record, as a create (or a move) leaves them.
func seedCarlokuSpace(t *testing.T, r *carlokuRig, host string, age time.Duration) int64 {
	t.Helper()
	id := insertSpaceRow(t, r.s.db, host, time.Now().Add(-age).Unix())
	label := carlokuLabel(host)
	r.console.bundles[label] = map[string]carlokuVar{"LCHAT_ENTITLEMENT": {Key: "LCHAT_ENTITLEMENT", Kind: "env", Value: "free"}}
	r.console.instances[host] = label
	r.relay.tokens["old"] = host
	return id
}

// The member delete: instance gone, bundle emptied, push token revoked,
// ledger row cleared; controld never asked (there is none here).
func TestCarlokuMemberDelete(t *testing.T) {
	r := newCarlokuRig(t)
	code, out := r.create(t, `{"requester":"u1"}`)
	if code != http.StatusCreated {
		t.Fatalf("create: %d %v", code, out)
	}
	host := out["host"].(string)
	req := httptest.NewRequest("DELETE", "/api/instances/"+host+"?requester=u1", nil)
	req.Header.Set("Authorization", "Bearer "+r.caller)
	w := httptest.NewRecorder()
	r.s.handler().ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("delete: %d %s", w.Code, w.Body.String())
	}
	if _, ok := r.console.instances[host]; ok || len(r.console.bundles[carlokuLabel(host)]) != 0 || len(r.relay.tokens) != 0 {
		t.Fatalf("left behind: instances %v bundle %v push %v", r.console.instances, r.console.bundles[carlokuLabel(host)], r.relay.tokens)
	}
	if _, _, _, ok, _ := r.s.db.spaceByHost(host); ok {
		t.Fatal("ledger row kept")
	}
}

// The reaper: a fresh never-claimed report reaps through Carloku; a stale
// one wakes the space and keeps it; a used one is kept.
func TestCarlokuReaper(t *testing.T) {
	r := newCarlokuRig(t)
	r.s.reapAfter = 14 * 24 * time.Hour
	now := time.Now().Unix()
	idle := seedCarlokuSpace(t, r, "idl.11ch.at", 20*24*time.Hour)
	r.s.db.recordSpaceReport(idle, controlapi.Stats{Members: 1, People: 1}, now)
	used := seedCarlokuSpace(t, r, "use.11ch.at", 20*24*time.Hour)
	r.s.db.recordSpaceReport(used, controlapi.Stats{Members: 1, People: 1, HasContent: true}, now)
	stale := seedCarlokuSpace(t, r, "slp.11ch.at", 20*24*time.Hour)
	r.s.db.recordSpaceReport(stale, controlapi.Stats{Members: 1, People: 1}, now-3*24*3600)
	woken := make(chan string, 4)
	r.s.spaceBaseFor = func(host string) string { woken <- host; return "http://127.0.0.1:1" }

	reaped, kept := r.s.reapOnce(time.Now())
	if reaped != 1 || kept != 1 {
		t.Fatalf("reaped %d kept %d", reaped, kept)
	}
	if _, ok := r.console.instances["idl.11ch.at"]; ok || len(r.console.bundles["idl"]) != 0 {
		t.Fatal("the idle space wasn't deleted on Carloku")
	}
	if _, ok := r.console.instances["slp.11ch.at"]; !ok {
		t.Fatal("a space with a stale report was reaped")
	}
	select {
	case h := <-woken:
		if h != "slp.11ch.at" {
			t.Fatalf("woke %s", h)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the stale space wasn't woken")
	}
}

// The drill reap only reaches drill spaces, waits for a report, and keeps
// the reaper's guards.
func TestCarlokuDrillReap(t *testing.T) {
	r := newCarlokuRig(t)
	r.s.adminHash = tokens.Hash("adm")
	post := func(body string) (int, string) {
		req := httptest.NewRequest("POST", "/api/admin/drill/reap", strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer adm")
		w := httptest.NewRecorder()
		r.s.handler().ServeHTTP(w, req)
		return w.Code, w.Body.String()
	}
	seedCarlokuSpace(t, r, "mem.11ch.at", time.Hour) // a member's space
	if code, _ := post(`{"host":"mem.11ch.at"}`); code != http.StatusNotFound {
		t.Fatalf("a member's space was reachable: %d", code)
	}
	id := seedCarlokuSpace(t, r, "drl.11ch.at", time.Minute)
	r.s.db.sql.Exec(`UPDATE spaces SET caller_id = ?, requester = ? WHERE id = ?`, drillRequester, drillRequester, id)
	r.s.spaceBaseFor = func(string) string { return "http://127.0.0.1:1" }
	if code, _ := post(`{"host":"drl.11ch.at"}`); code != http.StatusConflict {
		t.Fatalf("no report yet: %d", code)
	}
	r.s.db.recordSpaceReport(id, controlapi.Stats{Members: 1, People: 1}, time.Now().Unix())
	if code, body := post(`{"host":"drl.11ch.at"}`); code != http.StatusOK {
		t.Fatalf("drill reap: %d %s", code, body)
	}
	if _, ok := r.console.instances["drl.11ch.at"]; ok {
		t.Fatal("not deleted")
	}
}

// AI opt-in on a Carloku space says "not yet" instead of pretending.
func TestCarlokuAIOptInNotYet(t *testing.T) {
	r := newCarlokuRig(t)
	id := seedCarlokuSpace(t, r, "ai1.11ch.at", time.Hour)
	if err := r.s.db.setMeterTokenHash(id, tokens.Hash("mt")); err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest("POST", "/api/ai-optin", nil)
	req.Header.Set("Authorization", "Bearer mt")
	w := httptest.NewRecorder()
	r.s.handler().ServeHTTP(w, req)
	if w.Code != http.StatusNotImplemented || !strings.Contains(w.Body.String(), "not_yet") {
		t.Fatalf("ai-optin: %d %s", w.Code, w.Body.String())
	}
}
