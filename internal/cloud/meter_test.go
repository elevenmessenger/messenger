package cloud

import (
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"lchat/internal/controlapi"
	"lchat/internal/httpjson"
)

func TestMeterOnceRecordsReadings(t *testing.T) {
	db := openTestStore(t)
	idA := insertSpaceRow(t, db, "a.11ch.at", 1000)
	idB := insertSpaceRow(t, db, "b.11ch.at", 1000)
	// A pending create (NULL host) is never swept.
	if _, err := db.sql.Exec(`INSERT INTO spaces(host, caller_id, requester, created_at) VALUES(NULL,'c','r',1)`); err != nil {
		t.Fatal(err)
	}

	bytesByHost := map[string]int64{"a.11ch.at": 12345, "b.11ch.at": 0}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /instances/{host}/stats", func(w http.ResponseWriter, r *http.Request) {
		h := r.PathValue("host")
		if h == "b.11ch.at" {
			w.WriteHeader(http.StatusInternalServerError) // stats down for b
			return
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"storage_bytes": bytesByHost[h], "setup_complete": true, "members": 3})
	})
	sock := fakeControl(t, mux.ServeHTTP)
	s := &server{db: db, control: controlapi.Client(sock), controlToken: "t"}

	if metered := s.meterOnce(); metered != 1 {
		t.Fatalf("metered = %d, want 1 (a recorded, b skipped)", metered)
	}
	spaces, err := db.listSpaces("c", "r")
	if err != nil {
		t.Fatal(err)
	}
	byHost := map[string]Space{}
	for _, sp := range spaces {
		byHost[sp.Host] = sp
	}
	if got := byHost["a.11ch.at"]; got.StorageBytes != 12345 || got.MeteredAt == 0 || !got.SetupComplete || got.Members != 3 {
		t.Errorf("a = %+v, want 12345 bytes, claimed-ness recorded, timestamp", got)
	}
	if got := byHost["b.11ch.at"]; got.StorageBytes != 0 || got.MeteredAt != 0 || got.SetupComplete {
		t.Errorf("b = %+v, want untouched (stats error is a skip)", got)
	}
	_ = idA
	_ = idB

	// A later sweep refreshes the reading, never accumulates.
	bytesByHost["a.11ch.at"] = 200
	before := time.Now().Unix()
	s.meterOnce()
	spaces, _ = db.listSpaces("c", "r")
	for _, sp := range spaces {
		if sp.Host == "a.11ch.at" && (sp.StorageBytes != 200 || sp.MeteredAt < before) {
			t.Errorf("refresh: %+v, want 200 bytes, fresh timestamp", sp)
		}
	}
}

func TestParseByteSizeAndCaps(t *testing.T) {
	for in, want := range map[string]int64{
		"25GB": 25e9, "2TB": 2e12, "500MB": 5e8, "1024": 1024, "10 GB": 10e9, "1kb": 1000,
	} {
		if got, err := parseByteSize(in); err != nil || got != want {
			t.Errorf("parseByteSize(%q) = %d, %v; want %d", in, got, err, want)
		}
	}
	for _, bad := range []string{"", "-5GB", "0", "GB", "ten GB"} {
		if _, err := parseByteSize(bad); err == nil {
			t.Errorf("parseByteSize(%q) accepted, want error", bad)
		}
	}

	caps, _, err := parseStorageCaps("free=10GB, family=25GB,business=2TB")
	if err != nil || caps["free"] != 10e9 || caps["family"] != 25e9 || caps["business"] != 2e12 {
		t.Fatalf("caps = %v, %v", caps, err)
	}
	if c, sc, err := parseStorageCaps(""); c != nil || sc != nil || err != nil {
		t.Errorf("empty caps = %v, %v; want nil, nil (enforcement off)", c, err)
	}
	if _, _, err := parseStorageCaps("free=banana"); err == nil {
		t.Error("garbage cap accepted")
	}
}

// quotaControl fakes controld's stats + quota endpoints, recording pushes.
func quotaControl(t *testing.T, bytesByHost map[string]int64, pushed map[string]int64) string {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /instances/{host}/stats", func(w http.ResponseWriter, r *http.Request) {
		httpjson.Write(w, http.StatusOK, map[string]any{"storage_bytes": bytesByHost[r.PathValue("host")]})
	})
	mux.HandleFunc("POST /instances/{host}/quota", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Bytes int64 `json:"bytes"`
		}
		json.NewDecoder(r.Body).Decode(&req)
		pushed[r.PathValue("host")] = req.Bytes
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
	})
	return fakeControl(t, mux.ServeHTTP)
}

// TestQuotaPushOnUpgradeAndSweep pins the enforcement loop: a webhook upgrade
// pushes the tier's cap immediately; the meter sweep reconciles free spaces
// and downgrades.
func TestQuotaPushOnUpgradeAndSweep(t *testing.T) {
	db := openTestStore(t)
	paidID := insertSpaceRow(t, db, "paid.11ch.at", 1000)
	insertSpaceRow(t, db, "free.11ch.at", 1000)

	pushed := map[string]int64{}
	sock := quotaControl(t, map[string]int64{"paid.11ch.at": 1, "free.11ch.at": 1}, pushed)
	s := &server{
		db: db, control: controlapi.Client(sock), controlToken: "t",
		storageCaps: map[string]int64{"free": 10e9, "family": 25e9},
	}

	// The upgrade path (what the checkout webhook calls).
	if err := db.markSpacePaid(paidID, "cus", "sub", "family", ""); err != nil {
		t.Fatal(err)
	}
	s.pushQuotaByID(paidID)
	if pushed["paid.11ch.at"] != 25e9 {
		t.Fatalf("upgrade push = %d, want 25GB", pushed["paid.11ch.at"])
	}

	// The sweep reconciles the free space (never pushed) — and doesn't
	// re-push the paid one (already at its cap).
	delete(pushed, "paid.11ch.at")
	s.meterOnce()
	if pushed["free.11ch.at"] != 10e9 {
		t.Fatalf("sweep push = %d, want 10GB", pushed["free.11ch.at"])
	}
	if _, again := pushed["paid.11ch.at"]; again {
		t.Error("sweep re-pushed an already-correct quota")
	}

	// A lapse (subscription deleted → free) re-applies the free cap.
	if err := db.setEntitlement(paidID, entFree, 0); err != nil {
		t.Fatal(err)
	}
	s.pushQuotaByID(paidID)
	if pushed["paid.11ch.at"] != 10e9 {
		t.Fatalf("lapse push = %d, want back to 10GB", pushed["paid.11ch.at"])
	}

	// No caps configured → nothing pushes anywhere.
	pushed2 := map[string]int64{}
	sock2 := quotaControl(t, map[string]int64{"paid.11ch.at": 1, "free.11ch.at": 1}, pushed2)
	s2 := &server{db: db, control: controlapi.Client(sock2), controlToken: "t"}
	s2.meterOnce()
	s2.pushQuotaByID(paidID)
	if len(pushed2) != 0 {
		t.Errorf("unconfigured caps pushed: %v", pushed2)
	}
}
