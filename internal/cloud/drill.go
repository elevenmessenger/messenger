package cloud

// 🤖 The operator drill (docs/cloud-on-carloku.md § Run order): one real
// create through the live create path while creation is still paused for
// members, timed, so the Carloku path is proven before anyone depends on it.
// Gated by cloud's admin token; driven by `ops cloud carloku drill` from the
// operator's own terminal. The drill space is an ordinary free space owned
// by the requester "ops-drill" (a real sqid, its id spent like any other),
// and the drill's reap deletes it again through the same delete path.

import (
	"log"
	"net/http"
	"time"

	"lchat/internal/httpjson"
)

const drillRequester = "ops-drill"

// drillCreateHandler: POST /api/admin/drill/create. Answers the host and the
// create-to-ready time, and whether a setup link was minted, never the link
// itself: the drill only proves the path, nobody claims the space.
func (s *server) drillCreateHandler(w http.ResponseWriter, r *http.Request) {
	if s.carlokuProv == nil {
		httpjson.ErrorCode(w, http.StatusConflict, "carloku_off", "the Carloku create path is off (no LCHAT_CARLOKU_PROVISION_TOKEN)")
		return
	}
	id, _, err := s.db.allocateSpace(drillRequester, drillRequester, 0)
	if err != nil {
		httpjson.ErrorCode(w, http.StatusInternalServerError, "create_failed", "db error")
		return
	}
	hostID, err := s.spaceHostID(r.Context(), id)
	if err != nil {
		s.db.deleteSpaceByID(id)
		httpjson.ErrorCode(w, http.StatusServiceUnavailable, "create_failed", "address allocation is unavailable")
		return
	}
	slug, err := spaceSlug(hostID)
	if err != nil {
		s.db.deleteSpaceByID(id)
		httpjson.ErrorCode(w, http.StatusInternalServerError, "create_failed", "address generation failed")
		return
	}
	host := slug + "." + s.baseDomain
	start := time.Now()
	status, body, err := s.provisionUnpaused(id, host, entFree, "Drill")
	took := time.Since(start).Round(100 * time.Millisecond)
	if err != nil || status != http.StatusCreated {
		s.db.deleteSpaceByID(id)
		msg, _ := body["message"].(string)
		if err != nil {
			msg = err.Error()
		}
		log.Printf("cloud: drill create %s failed after %s: HTTP %d %s", host, took, status, msg)
		httpjson.Write(w, http.StatusBadGateway, map[string]any{"error": "drill_failed", "host": host,
			"status": status, "message": msg, "seconds": took.Seconds()})
		return
	}
	if err := s.db.finalizeSpace(id, host); err != nil {
		log.Printf("cloud: drill finalize %s (id %d): %v", host, id, err)
	}
	link, _ := body["setup_link"].(string)
	log.Printf("cloud: drill created %s (id %d) in %s", host, id, took)
	httpjson.Write(w, http.StatusCreated, map[string]any{"host": host, "seconds": took.Seconds(),
		"setup_link_minted": link != "", "carloku": s.carlokuProv != nil})
}
