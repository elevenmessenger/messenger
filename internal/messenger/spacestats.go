package messenger

// 🤖 This space's own usage report to cloud (docs/cloud-on-carloku.md
// § Usage in). Cloud's meter and reaper used to read these facts from
// controld, which reads the database on the router box; a space on Carloku
// isn't there, so it sends them itself. Same four facts, counted by the same
// code (controlapi.ReadStatus), plus storage.

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"lchat/internal/controlapi"
)

// spaceStatsEvery: daily while awake. The first report goes out shortly
// after boot, so a space that wakes, serves and sleeps again (Carloku
// hibernation) still reports once per wake.
const (
	spaceStatsEvery = 24 * time.Hour
	spaceStatsFirst = time.Minute
)

func (s *Server) runSpaceStatsReporter() {
	if s.meterURL == "" || s.meterToken == "" {
		return
	}
	t := time.NewTimer(spaceStatsFirst)
	for range t.C {
		if err := s.reportSpaceStats(); err != nil {
			log.Printf("space-stats: %v", err)
		}
		t.Reset(spaceStatsEvery)
	}
}

// spaceStatsURL derives the report endpoint from the meter URL cloud hands
// out (its AI usage relay, ".../api/usage"): same service, sibling path.
func spaceStatsURL(meterURL string) string {
	return strings.TrimSuffix(strings.TrimRight(meterURL, "/"), "/api/usage") + "/api/space-stats"
}

// spaceStatsNow gathers the report. Storage is the database files plus the
// uploads the space records (blobs.size), which counts uploads wherever they
// live, on disk or in S3.
func (s *Server) spaceStatsNow() (controlapi.Stats, error) {
	var st controlapi.Stats
	var err error
	st.Members, st.People, st.SetupComplete, st.HasContent, err = controlapi.ReadStatus(s.db.sql)
	if err != nil {
		return st, err
	}
	blobs, err := s.db.blobBytesTotal()
	if err != nil {
		return st, err
	}
	st.StorageBytes = blobs
	if s.dbPath != "" {
		for _, suffix := range []string{"", "-wal", "-shm"} {
			if info, err := os.Stat(s.dbPath + suffix); err == nil {
				st.StorageBytes += info.Size()
			}
		}
	}
	// The name is plaintext branding (AGENTS.md § The one rule), already
	// public on this space's own join page, so Eleven's operators may see it.
	// Never while it's sealed, and never the compiled-in default. Only a space
	// Eleven hosts has an entitlement, and that flag is also what makes the
	// Admin app's Privacy text say so (adminpanel.js): no text, no name.
	if s.entitlement != "" && !s.db.brandingSealed() && s.db.groupNameSet() {
		st.Name = s.db.getGroupName()
	}
	return st, nil
}

// reportSpaceStatsSoon sends a report now rather than at the next daily one:
// sealing a space's name also takes back the copy cloud holds.
func (s *Server) reportSpaceStatsSoon() {
	if s.meterURL == "" || s.meterToken == "" {
		return
	}
	go func() {
		if err := s.reportSpaceStats(); err != nil {
			log.Printf("space-stats: %v", err)
		}
	}()
}

func (s *Server) reportSpaceStats() error {
	st, err := s.spaceStatsNow()
	if err != nil {
		return err
	}
	body, _ := json.Marshal(st)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "POST", spaceStatsURL(s.meterURL), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+s.meterToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("cloud answered %d", resp.StatusCode)
	}
	return nil
}
