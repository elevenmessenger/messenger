package cloud

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"lchat/internal/e2ee"
	"lchat/internal/tokens"
)

// 🤖 Bots on AI opt-in for Carloku spaces, against two fake console apps: the
// spaces' app (the carlokuRig) and the bots app beside it.

type botsRig struct {
	*carlokuRig
	bots *consoleFake
}

func newBotsRig(t *testing.T) *botsRig {
	t.Helper()
	r := newCarlokuRig(t)
	bots, bts := newConsoleFakeApp(t, "eleven-bots")
	op, inst := bots.clients(bts)
	r.s.bots = &carlokuBots{config: op, prov: inst}
	// What `ops carloku bots` left in the bots app's default bundle.
	bots.bundles[""] = map[string]carlokuVar{
		"LCHAT_SPACE_DOMAIN": {Key: "LCHAT_SPACE_DOMAIN", Kind: "env", Value: "11ch.at"},
		"ANTHROPIC_API_KEY":  {Key: "ANTHROPIC_API_KEY", Kind: "secret"},
	}
	bots.envelopes[""] = map[string]string{"ANTHROPIC_API_KEY": "sealed-by-an-operator"}
	return &botsRig{carlokuRig: r, bots: bots}
}

// optIn calls the opt-in as space <host> would, with its meter token.
func (r *botsRig) optIn(t *testing.T, invite string) (int, map[string]any) {
	t.Helper()
	body := ""
	if invite != "" {
		raw, _ := json.Marshal(map[string]string{"eleven_invite": invite})
		body = string(raw)
	}
	req := httptest.NewRequest("POST", "/api/ai-optin", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer mt")
	w := httptest.NewRecorder()
	r.s.handler().ServeHTTP(w, req)
	out := map[string]any{}
	json.Unmarshal(w.Body.Bytes(), &out)
	return w.Code, out
}

func (r *botsRig) seedOptInSpace(t *testing.T, host string) int64 {
	t.Helper()
	id := seedCarlokuSpace(t, r.carlokuRig, host, time.Hour)
	if err := r.s.db.setMeterTokenHash(id, tokens.Hash("mt")); err != nil {
		t.Fatal(err)
	}
	return id
}

func testInvite(t *testing.T) string {
	t.Helper()
	secret, err := e2ee.RandomSecret()
	if err != nil {
		t.Fatal(err)
	}
	return secret
}

// The whole path: the invite lands sealed in the bots bundle under the name
// the sidecar reads, the sidecar is created, the operator's Anthropic key is
// untouched, and a repeat is idempotent.
func TestCarlokuAIOptInProvisions(t *testing.T) {
	r := newBotsRig(t)
	id := r.seedOptInSpace(t, "ai1.11ch.at")
	inv := testInvite(t)

	code, out := r.optIn(t, inv)
	if code != http.StatusOK || out["invite_used"] != true {
		t.Fatalf("opt-in: %d %v", code, out)
	}
	if !r.bots.sidecars["ai1"] {
		t.Fatalf("no sidecar: %v", r.bots.log)
	}
	if v := r.bots.bundles[""]["LCHAT_ELEVEN_INVITE_AI1"]; v.Kind != "secret" || v.Value != "" {
		t.Fatalf("invite var: %+v", v)
	}
	if got := r.bots.opened(t, "", "LCHAT_ELEVEN_INVITE_AI1"); got != inv {
		t.Fatal("the sealed invite didn't open to the space's invite")
	}
	if r.bots.envelopes[""]["ANTHROPIC_API_KEY"] != "sealed-by-an-operator" {
		t.Fatal("cloud touched the Anthropic key")
	}
	if due, _ := r.s.db.botInvitesBefore(time.Now().Add(time.Minute).Unix()); due[id] != "ai1.11ch.at" {
		t.Fatalf("invite time not recorded: %v", due)
	}

	// A space that already has its Eleven asks without an invite.
	code, out = r.optIn(t, "")
	if code != http.StatusOK || out["invite_used"] != false {
		t.Fatalf("repeat without invite: %d %v", code, out)
	}
	// A fresh invite for a running sidecar is still sealed (one that never
	// claimed picks it up), and no second sidecar is made.
	inv2 := testInvite(t)
	code, out = r.optIn(t, inv2)
	if code != http.StatusOK || out["invite_used"] != true || !strings.Contains(out["detail"].(string), "refreshed") {
		t.Fatalf("repeat with invite: %d %v", code, out)
	}
	if got := r.bots.opened(t, "", "LCHAT_ELEVEN_INVITE_AI1"); got != inv2 {
		t.Fatal("the newer invite wasn't sealed")
	}
	n := 0
	for _, l := range r.bots.log {
		if strings.HasPrefix(l, "sidecar ") {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("%d sidecar creates", n)
	}
}

// Refusals leave nothing in the bots bundle and tell the space to drop its
// invite.
func TestCarlokuAIOptInRefusals(t *testing.T) {
	t.Run("no sidecar and no invite", func(t *testing.T) {
		r := newBotsRig(t)
		r.seedOptInSpace(t, "ai2.11ch.at")
		if code, out := r.optIn(t, ""); code != http.StatusBadRequest || out["error"] != "invite_required" {
			t.Fatalf("%d %v", code, out)
		}
	})
	t.Run("not an invite", func(t *testing.T) {
		r := newBotsRig(t)
		r.seedOptInSpace(t, "ai2.11ch.at")
		if code, _ := r.optIn(t, "x\ny"); code != http.StatusBadRequest {
			t.Fatalf("%d", code)
		}
		if len(r.bots.bundles[""]) != 2 {
			t.Fatalf("bundle written: %v", r.bots.bundles[""])
		}
	})
	t.Run("a host the bots app doesn't serve", func(t *testing.T) {
		r := newBotsRig(t)
		r.seedOptInSpace(t, "ai2.11ch.at")
		r.bots.bundles[""]["LCHAT_SPACE_DOMAIN"] = carlokuVar{Key: "LCHAT_SPACE_DOMAIN", Kind: "env", Value: "example.org"}
		if code, out := r.optIn(t, testInvite(t)); code != http.StatusConflict || out["invite_used"] != false {
			t.Fatalf("%d %v", code, out)
		}
		if len(r.bots.sidecars) != 0 || len(r.bots.bundles[""]) != 2 {
			t.Fatal("provisioned for a host the sidecar can't derive")
		}
	})
	for name, setup := range map[string]func(*consoleFake){
		"plan cap":    func(f *consoleFake) { f.full = true },
		"name in use": func(f *consoleFake) { f.taken["ai2"] = true },
	} {
		t.Run(name, func(t *testing.T) {
			r := newBotsRig(t)
			id := r.seedOptInSpace(t, "ai2.11ch.at")
			setup(r.bots)
			code, out := r.optIn(t, testInvite(t))
			if code == http.StatusOK || out["invite_used"] != false {
				t.Fatalf("%d %v", code, out)
			}
			if name == "plan cap" && out["error"] != "at_capacity" {
				t.Fatalf("cap answer: %v", out)
			}
			if _, ok := r.bots.bundles[""]["LCHAT_ELEVEN_INVITE_AI2"]; ok {
				t.Fatal("invite left in the bots bundle")
			}
			if due, _ := r.s.db.botInvitesBefore(time.Now().Add(time.Minute).Unix()); len(due) != 0 || id == 0 {
				t.Fatalf("invite still recorded: %v", due)
			}
		})
	}
}

// The operate credential can't reach the sidecar doors (and the reverse),
// as on the console.
func TestCarlokuSidecarDoorsNeedInstance(t *testing.T) {
	r := newBotsRig(t)
	if err := r.s.bots.config.createSidecar("x"); err == nil {
		t.Fatal("the operate token created a sidecar")
	}
	if _, err := r.s.bots.prov.bundle(""); err == nil {
		t.Fatal("the instance token read the bots bundle")
	}
}

// The sweep unsets only invites past their hour, in one write, and clears
// their record; a fresh one stays.
func TestSweepBotInvites(t *testing.T) {
	r := newBotsRig(t)
	old := r.seedOptInSpace(t, "old.11ch.at")
	if code, _ := r.optIn(t, testInvite(t)); code != http.StatusOK {
		t.Fatal(code)
	}
	r.s.db.setBotInviteAt(old, time.Now().Add(-2*time.Hour).Unix())
	fresh := insertSpaceRow(t, r.s.db, "new.11ch.at", time.Now().Unix())
	r.s.bots.config.setVars("", "", "t", nil, map[string]string{"LCHAT_ELEVEN_INVITE_NEW": testInvite(t)})
	r.s.db.setBotInviteAt(fresh, time.Now().Unix())

	r.s.sweepBotInvites(time.Now())
	b := r.bots.bundles[""]
	if _, ok := b["LCHAT_ELEVEN_INVITE_OLD"]; ok {
		t.Fatal("the spent invite is still there")
	}
	if _, ok := b["LCHAT_ELEVEN_INVITE_NEW"]; !ok {
		t.Fatal("the fresh invite was unset")
	}
	if _, ok := b["ANTHROPIC_API_KEY"]; !ok {
		t.Fatal("the sweep unset the Anthropic key")
	}
	due, _ := r.s.db.botInvitesBefore(time.Now().Add(2 * time.Hour).Unix())
	if _, ok := due[old]; ok || due[fresh] == "" {
		t.Fatalf("records after the sweep: %v", due)
	}
}

// Deleting a space retires its bot sidecar and any invite it still has.
func TestCarlokuDeleteRetiresBotSidecar(t *testing.T) {
	r := newBotsRig(t)
	r.seedOptInSpace(t, "del.11ch.at")
	if code, _ := r.optIn(t, testInvite(t)); code != http.StatusOK {
		t.Fatal(code)
	}
	if gone, err := r.s.deleteSpace("del.11ch.at", nil); !gone || err != nil {
		t.Fatalf("delete: %v %v", gone, err)
	}
	if r.bots.sidecars["del"] {
		t.Fatal("bot sidecar kept")
	}
	if _, ok := r.bots.bundles[""]["LCHAT_ELEVEN_INVITE_DEL"]; ok {
		t.Fatal("bot invite kept")
	}
}
