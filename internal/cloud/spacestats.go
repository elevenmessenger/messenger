package cloud

// 🤖 A space's own usage report (docs/cloud-on-carloku.md § Usage in). The
// meter and the reaper used to read every space's stats from controld, which
// reads the space's database on the router box. A space on Carloku isn't on
// that box, so it now reports the same facts itself (spacestats.go), on boot
// and daily, authenticated by its meter token like its AI usage relay.

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"time"

	"lchat/internal/controlapi"
	"lchat/internal/httpjson"
	"lchat/internal/tokens"
)

// spaceReportFresh is how long a space's own report outranks controld. A
// space reports on every boot or wake and daily while awake; one that has
// slept longer than this falls back to controld, and on Carloku (where
// controld can't see it) that is an error, so the meter and the reaper
// skip it: never a reap on missing data.
const spaceReportFresh = 36 * time.Hour

// maxSpaceName bounds a reported name, in bytes: a space's own limit is 60
// characters (renameGroup), up to 4 bytes each.
const maxSpaceName = 240

func (s *server) spaceStatsHandler(w http.ResponseWriter, r *http.Request) {
	spaceID, ok := s.db.spaceByMeterToken(tokens.Bearer(r))
	if !ok {
		httpjson.Write(w, http.StatusForbidden, map[string]any{"error": "bad meter token"})
		return
	}
	var st controlapi.Stats
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&st) != nil ||
		len(st.Name) > maxSpaceName || st.Members < 0 || st.People < 0 || st.People > st.Members || st.StorageBytes < 0 {
		httpjson.Write(w, http.StatusBadRequest, map[string]any{"error": "bad request"})
		return
	}
	if err := s.db.recordSpaceReport(spaceID, st, time.Now().Unix()); err != nil {
		log.Printf("cloud: space-stats space %d: %v", spaceID, err)
		httpjson.Write(w, http.StatusInternalServerError, map[string]any{"error": "ledger error"})
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// spaceStats is what the meter and the reaper decide from: the space's own
// report when it's fresh, else controld's read (a space still on the router
// box that hasn't reported yet).
func (s *server) spaceStats(id int64, host string) (controlapi.Stats, error) {
	if st, at, err := s.db.spaceReport(id); err == nil && at > 0 &&
		time.Since(time.Unix(at, 0)) < spaceReportFresh {
		return st, nil
	}
	if s.control == nil {
		// No control daemon (cloud off the router box): the report is the
		// only source, and without a fresh one there's nothing to decide on.
		return controlapi.Stats{}, errors.New("no fresh report from the space")
	}
	return s.controlStats(host)
}

// recordSpaceReport stores a space's own stats report. The name is replaced
// every time, so a space that seals its name takes it back from here.
func (db *store) recordSpaceReport(id int64, st controlapi.Stats, at int64) error {
	_, err := db.sql.Exec(`UPDATE spaces SET reported_at = ?, reported_members = ?, reported_people = ?,
		reported_setup = ?, reported_content = ?, reported_storage = ?, reported_name = ? WHERE id = ?`,
		at, st.Members, st.People, st.SetupComplete, st.HasContent, st.StorageBytes, st.Name, id)
	return err
}

// spaceReport returns a space's last own report and when it was sent (0: never).
func (db *store) spaceReport(id int64) (st controlapi.Stats, at int64, err error) {
	err = db.sql.QueryRow(`SELECT reported_at, reported_members, reported_people, reported_setup,
		reported_content, reported_storage FROM spaces WHERE id = ?`, id).
		Scan(&at, &st.Members, &st.People, &st.SetupComplete, &st.HasContent, &st.StorageBytes)
	return st, at, err
}
