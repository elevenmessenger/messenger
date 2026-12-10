package cloud

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"

	"lchat/internal/controlapi"
	"lchat/internal/httpjson"
)

// 🤖 fakeCarloku stands in for the Carloku console's config doors: one
// default bundle listing the named bundles, and named bundles holding vars.
// A PUT updates the named bundle (as plain vars, replacing any secret of the
// same name) and bumps its version; a stale if_version gets 412.
type fakeCarloku struct {
	mu      sync.Mutex
	bundles map[string]map[string]carlokuVar // label → key → var
	version map[string]int
	puts    []map[string]any
	auth    string
}

func newFakeCarloku(t *testing.T, bundles map[string]map[string]carlokuVar) (*fakeCarloku, *carlokuClient) {
	t.Helper()
	f := &fakeCarloku{bundles: bundles, version: map[string]int{}}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/cli/apps/bdr/eleven/config", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.auth = r.Header.Get("Authorization")
		env := r.URL.Query().Get("environment")
		if env == "" {
			names := []string{}
			for n := range f.bundles {
				names = append(names, n)
			}
			httpjson.Write(w, http.StatusOK, map[string]any{"version": "d", "environments": names})
			return
		}
		vars := []carlokuVar{}
		for _, v := range f.bundles[env] {
			vars = append(vars, v)
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"version": f.ver(env), "vars": vars})
	})
	mux.HandleFunc("PUT /api/cli/apps/bdr/eleven/config", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		var body struct {
			Environment string                       `json:"environment"`
			Set         map[string]map[string]string `json:"set"`
			IfVersion   string                       `json:"if_version"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		if body.IfVersion != "" && body.IfVersion != f.ver(body.Environment) {
			httpjson.Write(w, http.StatusPreconditionFailed, map[string]any{"error": "moved", "version": f.ver(body.Environment)})
			return
		}
		rec := map[string]any{"environment": body.Environment, "if_version": body.IfVersion}
		for k, v := range body.Set {
			f.bundles[body.Environment][k] = carlokuVar{Key: k, Kind: v["kind"], Value: v["value"]}
			rec[k] = v["kind"] + ":" + v["value"]
		}
		f.puts = append(f.puts, rec)
		f.version[body.Environment]++
		httpjson.Write(w, http.StatusOK, map[string]any{"result": "ok"})
	})
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)
	return f, &carlokuClient{base: ts.URL, account: "bdr", app: "eleven", token: "op-tok", http: ts.Client()}
}

func (f *fakeCarloku) ver(env string) string { return "v" + string(rune('0'+f.version[env])) }

// A moved space's upgrade lands in its Carloku bundle as plain vars, its
// sealed entitlement replaced in the same write; nothing goes to controld.
func TestCarlokuPlanPushOnUpgrade(t *testing.T) {
	db := openTestStore(t)
	id := insertSpaceRow(t, db, "win.11ch.at", 1000)
	f, ck := newFakeCarloku(t, map[string]map[string]carlokuVar{
		"win": {"LCHAT_ENTITLEMENT": {Key: "LCHAT_ENTITLEMENT", Kind: "secret"}},
	})
	// control is nil: any controld call would panic, proving it isn't made.
	s := &server{db: db, carloku: ck, storageCaps: map[string]int64{"free": 10e9, "family": 25e9}}
	if err := db.markSpacePaid(id, "cus", "sub", "family", ""); err != nil {
		t.Fatal(err)
	}
	s.pushQuotaByID(id)
	if len(f.puts) != 1 {
		t.Fatalf("want one write, got %v", f.puts)
	}
	p := f.puts[0]
	if p["environment"] != "win" || p["if_version"] != "v0" ||
		p["LCHAT_ENTITLEMENT"] != "env:paid" || p["LCHAT_BLOB_QUOTA_BYTES"] != "env:25000000000" || p["LCHAT_PAID_SEATS"] != "env:0" {
		t.Fatalf("write: %v", p)
	}
	if f.auth != "Bearer op-tok" {
		t.Fatalf("auth header %q", f.auth)
	}
	// Already in step: a second push writes nothing.
	s.pushQuotaByID(id)
	if len(f.puts) != 1 {
		t.Fatalf("an in-step bundle was rewritten: %v", f.puts)
	}
	// Even with no storage caps configured, the entitlement still moves.
	s2 := &server{db: db, carloku: ck}
	if err := db.setEntitlement(id, entFree, 0); err != nil {
		t.Fatal(err)
	}
	s2.pushQuotaByID(id)
	if len(f.puts) != 2 || f.puts[1]["LCHAT_ENTITLEMENT"] != "env:free" {
		t.Fatalf("lapse write: %v", f.puts)
	}
}

// Per-seat plans carry their billed seat count; others carry 0 (no limit).
func TestPlanVarsSeats(t *testing.T) {
	s := &server{seatCaps: map[string]int64{"business": 11e9}}
	if v := s.planVars(entPaid, "business", 7, 12); v["LCHAT_PAID_SEATS"] != "12" {
		t.Fatalf("per-seat: %v", v)
	}
	if v := s.planVars(entPaid, "family", 7, 12); v["LCHAT_PAID_SEATS"] != "0" {
		t.Fatalf("flat: %v", v)
	}
	if v := s.planVars(entFree, "business", 7, 12); v["LCHAT_PAID_SEATS"] != "0" {
		t.Fatalf("lapsed per-seat: %v", v)
	}
}

// The sweep: a moved space is pushed through Carloku, and neither its quota
// nor its replication goes to controld; a space still on the box keeps the
// controld path.
func TestMeterSweepSplitsCarlokuAndBox(t *testing.T) {
	db := openTestStore(t)
	insertSpaceRow(t, db, "win.11ch.at", 1000)
	insertSpaceRow(t, db, "box.11ch.at", 1000)
	pushed := map[string]int64{}
	sock := quotaControl(t, map[string]int64{"win.11ch.at": 1, "box.11ch.at": 1}, pushed)
	f, ck := newFakeCarloku(t, map[string]map[string]carlokuVar{"win": {}})
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t", carloku: ck,
		storageCaps: map[string]int64{"free": 10e9}}
	s.meterOnce()
	if _, viaBox := pushed["win.11ch.at"]; viaBox {
		t.Fatal("a Carloku space's quota went to controld")
	}
	if pushed["box.11ch.at"] != 10e9 {
		t.Fatalf("box space not pushed through controld: %v", pushed)
	}
	if len(f.puts) != 1 || f.puts[0]["environment"] != "win" || f.puts[0]["LCHAT_BLOB_QUOTA_BYTES"] != "env:10000000000" {
		t.Fatalf("carloku writes: %v", f.puts)
	}
}
