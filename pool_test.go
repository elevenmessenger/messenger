package main

// The free-pool gauge (pool.go): pure budget math, the cost-model config
// parser, the sweep's ledger round-trip, and the admin endpoint. No test here
// exercises admission control — slice 1 is a gauge and these tests pin that
// (nothing refuses, nothing actuates).

import (
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func near(t *testing.T, name string, got, want float64) {
	t.Helper()
	if math.Abs(got-want) > 1e-9 {
		t.Fatalf("%s = %v, want %v", name, got, want)
	}
}

// Easy-arithmetic cost model for the math tests.
func testPoolCfg() poolConfig {
	return poolConfig{
		maxShare:     25,
		revenueShare: 30,
		baseEURDay:   0.20,
		demoShare:    20,
		costs: poolCosts{
			fixedDay:     1.0,
			slotDay:      0.03,
			reqDay:       0.01,
			storageGBDay: 0.001,
			awakeFree:    0.5,
			awakeDemo:    1.0,
		},
	}
}

func TestParsePoolCostsDefaults(t *testing.T) {
	c, err := parsePoolCosts("")
	if err != nil {
		t.Fatal(err)
	}
	if c != defaultPoolCosts() {
		t.Fatalf("empty config should yield defaults, got %+v", c)
	}
}

func TestParsePoolCostsOverrides(t *testing.T) {
	c, err := parsePoolCosts("fixed_day=2.5, awake_demo=0.6")
	if err != nil {
		t.Fatal(err)
	}
	near(t, "fixedDay", c.fixedDay, 2.5)
	near(t, "awakeDemo", c.awakeDemo, 0.6)
	// Untouched keys keep their defaults.
	near(t, "slotDay", c.slotDay, defaultPoolCosts().slotDay)
}

func TestParsePoolCostsRejectsMistakes(t *testing.T) {
	for _, bad := range []string{"fixed=1.0", "fixed_day=abc", "slot_day=-1", "fixed_day"} {
		if _, err := parsePoolCosts(bad); err == nil {
			t.Fatalf("parsePoolCosts(%q) should error", bad)
		}
	}
}

// Zero revenue: the operator floor carries the pool, clamped by the X ceiling.
func TestComputePoolZeroRevenue(t *testing.T) {
	cfg := testPoolCfg()
	rows := []poolRow{
		{Entitlement: "free", StorageBytes: 1e9},
		{Entitlement: "free", StorageBytes: 1e9},
	}
	r := computePool(cfg, rows)
	// Each free space: 0.5*(0.03+0.01) + 1GB*0.001 = 0.021.
	near(t, "FreeCostDay", r.FreeCostDay, 0.042)
	near(t, "TotalCostDay", r.TotalCostDay, 1.042)
	// budget = min(25% x 1.042, max(0.20, 0)) = 0.20 — the floor wins at zero revenue.
	near(t, "BudgetDay", r.BudgetDay, 0.20)
	near(t, "Pressure", r.Pressure, 0.042/0.20)
	near(t, "DemoBudgetDay", r.DemoBudgetDay, 0.04)
	if r.FreeCount != 2 || r.PaidCount != 0 || r.DemoCount != 0 {
		t.Fatalf("counts = %d/%d/%d, want 2 free / 0 demo / 0 paid", r.FreeCount, r.DemoCount, r.PaidCount)
	}
}

// With revenue, the Y-term takes over — and the X ceiling clamps it.
func TestComputePoolRevenueClampedByCeiling(t *testing.T) {
	cfg := testPoolCfg()
	rows := []poolRow{
		{Entitlement: "free", StorageBytes: 1e9},
		{Entitlement: "free", StorageBytes: 1e9},
		{Entitlement: entPaid, Tier: "business", NetEURYear: 3650}, // €10/day net
	}
	r := computePool(cfg, rows)
	near(t, "NetRevenueDay", r.NetRevenueDay, 10)
	// Paid space still costs (0.5*0.04 = 0.02): total = 0.042+0.02+1.0 = 1.062.
	near(t, "TotalCostDay", r.TotalCostDay, 1.062)
	// revenue pool = 3.0 but the invariant cap = 25% x 1.062 = 0.2655 clamps.
	near(t, "BudgetDay", r.BudgetDay, 0.2655)
	if r.PaidCount != 1 {
		t.Fatalf("PaidCount = %d, want 1", r.PaidCount)
	}
}

// Demos cost at the demo awake fraction and count into free spend.
func TestComputePoolDemo(t *testing.T) {
	cfg := testPoolCfg()
	r := computePool(cfg, []poolRow{{Entitlement: "demo"}})
	// 1.0*(0.03+0.01) = 0.04, no storage.
	near(t, "FreeCostDay", r.FreeCostDay, 0.04)
	if r.DemoCount != 1 || r.FreeCount != 0 {
		t.Fatalf("counts = %d free / %d demo, want 0/1", r.FreeCount, r.DemoCount)
	}
}

func TestPoolStateThresholds(t *testing.T) {
	for _, tc := range []struct {
		pressure float64
		want     string
	}{{0, "green"}, {0.79, "green"}, {0.8, "amber"}, {0.99, "amber"}, {1.0, "red"}, {1.49, "red"}, {1.5, "deep_red"}} {
		if got := poolState(tc.pressure); got != tc.want {
			t.Fatalf("poolState(%v) = %q, want %q", tc.pressure, got, tc.want)
		}
	}
}

// The sweep reads the ledger, resolves net revenue from the price book, and
// records a reading that round-trips through pool_meter.
func TestPoolSweepRecordsReading(t *testing.T) {
	db := openTestCloudDB(t)
	free := insertSpaceRow(t, db, "free.example.com", 1000)
	paid := insertSpaceRow(t, db, "paid.example.com", 1000)
	if _, err := db.sql.Exec(`UPDATE spaces SET storage_bytes = 2000000000 WHERE id = ?`, free); err != nil {
		t.Fatal(err)
	}
	if _, err := db.sql.Exec(`UPDATE spaces SET entitlement = 'paid', tier = 'friends' WHERE id = ?`, paid); err != nil {
		t.Fatal(err)
	}
	s := &cloudServer{
		db:   db,
		pool: testPoolCfg(),
		billing: &stripeBilling{tiers: []billingTier{
			{Key: "friends", Name: "Friends", Label: "€40/year", Price: "price_f", NetEURYear: 36.5},
		}},
	}
	s.poolSweep(time.Unix(2_000_000_000, 0))

	ts, r, ok, err := db.latestPoolMeter()
	if err != nil || !ok {
		t.Fatalf("latestPoolMeter: ok=%v err=%v", ok, err)
	}
	if ts != 2_000_000_000 {
		t.Fatalf("ts = %d", ts)
	}
	if r.FreeCount != 1 || r.PaidCount != 1 || r.DemoCount != 0 {
		t.Fatalf("counts = %d/%d/%d", r.FreeCount, r.DemoCount, r.PaidCount)
	}
	near(t, "NetRevenueDay", r.NetRevenueDay, 36.5/365) // 0.1 — from the price book
	// free: 0.5*0.04 + 2GB*0.001 = 0.022; paid adds 0.02; fixed 1.0.
	near(t, "FreeCostDay", r.FreeCostDay, 0.022)
	near(t, "TotalCostDay", r.TotalCostDay, 1.042)
	if r.Pressure <= 0 {
		t.Fatalf("pressure = %v, want > 0", r.Pressure)
	}
}

// The gauge rides the meter sweep when enabled — and stays silent when off.
func TestMeterOnceRunsPoolSweep(t *testing.T) {
	db := openTestCloudDB(t)
	insertSpaceRow(t, db, "a.example.com", 1000)
	sock := fakeControl(t, func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{
			"members": 1, "setup_complete": true, "has_content": true, "storage_bytes": 1000,
		})
	})
	s := &cloudServer{db: db, control: controlClient(sock), controlToken: "t", pool: testPoolCfg()}
	s.meterOnce()
	if _, _, ok, _ := db.latestPoolMeter(); !ok {
		t.Fatal("meterOnce with the pool enabled should record a gauge reading")
	}

	// Pool off (the shipped default): same sweep, no reading.
	db2 := openTestCloudDB(t)
	insertSpaceRow(t, db2, "b.example.com", 1000)
	s2 := &cloudServer{db: db2, control: controlClient(sock), controlToken: "t"}
	s2.meterOnce()
	if _, _, ok, _ := db2.latestPoolMeter(); ok {
		t.Fatal("meterOnce with the pool off must not record a reading")
	}
}

func poolGET(t *testing.T, url, token string) (*http.Response, map[string]any) {
	t.Helper()
	req, err := http.NewRequest("GET", url+"/api/pool", nil)
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var body map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&body)
	return resp, body
}

func TestPoolHandler(t *testing.T) {
	db := openTestCloudDB(t)
	s := &cloudServer{db: db, adminHash: hashToken("admin-secret"), pool: testPoolCfg()}
	srv := httptest.NewServer(s.handler())
	defer srv.Close()

	// Admin-gated like the token surface.
	if resp, _ := poolGET(t, srv.URL, ""); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no token: HTTP %d, want 401", resp.StatusCode)
	}
	if resp, _ := poolGET(t, srv.URL, "wrong"); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("bad token: HTTP %d, want 401", resp.StatusCode)
	}

	// Enabled but never swept.
	resp, body := poolGET(t, srv.URL, "admin-secret")
	if resp.StatusCode != http.StatusOK || body["enabled"] != true || body["measured"] != false {
		t.Fatalf("pre-sweep: HTTP %d body %v", resp.StatusCode, body)
	}

	// After a sweep: the reading, labelled an estimate.
	insertSpaceRow(t, db, "c.example.com", 1000)
	s.poolSweep(time.Unix(2_000_000_000, 0))
	resp, body = poolGET(t, srv.URL, "admin-secret")
	if resp.StatusCode != http.StatusOK || body["measured"] != true || body["estimate"] != true {
		t.Fatalf("post-sweep: HTTP %d body %v", resp.StatusCode, body)
	}
	if body["state"] != "green" {
		t.Fatalf("state = %v, want green (one tiny free space)", body["state"])
	}
	if _, ok := body["pressure"].(float64); !ok {
		t.Fatalf("pressure missing: %v", body)
	}

	// Pool off: the endpoint says so instead of 404ing (status pages consume this).
	sOff := &cloudServer{db: db, adminHash: hashToken("admin-secret")}
	srvOff := httptest.NewServer(sOff.handler())
	defer srvOff.Close()
	resp, body = poolGET(t, srvOff.URL, "admin-secret")
	if resp.StatusCode != http.StatusOK || body["enabled"] != false {
		t.Fatalf("pool off: HTTP %d body %v", resp.StatusCode, body)
	}
}
