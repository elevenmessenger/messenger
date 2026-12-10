package messenger

// Contribution text is sealed to the member and current admins. Configuration
// is encrypted with the instance key; the server enforces enablement and ACLs.
import (
	"database/sql"
	"encoding/json"
	"io"
	"net/http"

	"lchat/internal/httpjson"
)

type contributeConfig struct {
	Enabled bool   `json:"enabled"`
	Blob    string `json:"blob"`
}

func (s *Server) contributionConfig() (contributeConfig, error) {
	var c contributeConfig
	raw, _, err := s.db.getConfig("contribute")
	if err == nil && raw != "" {
		err = json.Unmarshal([]byte(raw), &c)
	}
	return c, err
}
func (s *Server) getContribute(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.memberFor(w, r.URL.Query().Get("token"))
	if !ok {
		return
	}
	c, err := s.contributionConfig()
	if err != nil {
		httpjson.Error(w, 500, "Couldn't load Contribute")
		return
	}
	var blob string
	err = s.db.sql.QueryRow(`SELECT blob FROM contribution_blobs WHERE member_id=? AND recipient_id=?`, uid, uid).Scan(&blob)
	if err != nil && err != sql.ErrNoRows {
		httpjson.Error(w, 500, "Couldn't load your offer")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	httpjson.Write(w, 200, map[string]any{"settings": c, "blob": blob})
}
func (s *Server) postContributeConfig(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token string `json:"token"`
		contributeConfig
	}
	if json.NewDecoder(io.LimitReader(r.Body, 40<<10)).Decode(&req) != nil {
		httpjson.Error(w, 400, "Invalid configuration")
		return
	}
	if _, ok := s.tierAdmin(w, req.Token); !ok {
		return
	}
	if len(req.Blob) == 0 || len(req.Blob) > 32<<10 {
		httpjson.Error(w, 400, "Invalid configuration")
		return
	}
	raw, _ := json.Marshal(req.contributeConfig)
	if s.db.setConfig("contribute", string(raw)) != nil {
		httpjson.Error(w, 500, "Couldn't save configuration")
		return
	}
	httpjson.Write(w, 200, map[string]any{"ok": true})
}
func (s *Server) postContribution(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token string            `json:"token"`
		Blobs map[string]string `json:"blobs"`
	}
	if json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&req) != nil {
		httpjson.Error(w, 400, "Invalid offer")
		return
	}
	uid, ok := s.memberFor(w, req.Token)
	if !ok {
		return
	}
	c, err := s.contributionConfig()
	if err != nil {
		httpjson.Error(w, 500, "Couldn't load Contribute")
		return
	}
	if !c.Enabled {
		httpjson.Error(w, 409, "Contribute is paused")
		return
	}
	if len(req.Blobs) == 0 || len(req.Blobs) > 100 || req.Blobs[uid] == "" {
		httpjson.Error(w, 400, "Include your own encrypted copy")
		return
	}
	admins := 0
	for recipient, blob := range req.Blobs {
		if len(blob) == 0 || len(blob) > 32<<10 {
			httpjson.Error(w, 400, "Invalid encrypted offer")
			return
		}
		if s.db.userRole(recipient) == "admin" {
			admins++
		} else if recipient != uid {
			httpjson.Error(w, 400, "Offers may only be shared with organisers")
			return
		}
	}
	if admins == 0 {
		httpjson.Error(w, 400, "Include an organiser")
		return
	}
	tx, err := s.db.sql.Begin()
	if err != nil {
		httpjson.Error(w, 500, "Couldn't save offer")
		return
	}
	defer tx.Rollback()
	if _, err = tx.Exec(`DELETE FROM contribution_blobs WHERE member_id=?`, uid); err == nil {
		for recipient, blob := range req.Blobs {
			if _, err = tx.Exec(`INSERT INTO contribution_blobs(member_id,recipient_id,blob) VALUES(?,?,?)`, uid, recipient, blob); err != nil {
				break
			}
		}
	}
	if err != nil {
		httpjson.Error(w, 500, "Couldn't save offer")
		return
	}
	if err = tx.Commit(); err != nil {
		httpjson.Error(w, 500, "Couldn't save offer")
		return
	}
	httpjson.Write(w, 200, map[string]any{"ok": true})
}
func (s *Server) getContributionPool(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.tierAdmin(w, r.URL.Query().Get("token"))
	if !ok {
		return
	}
	rows, err := s.db.sql.Query(`SELECT b.member_id,b.blob,COALESCE(n.blob,'') FROM contribution_blobs b LEFT JOIN contribution_notes n ON n.member_id=b.member_id AND n.recipient_id=b.recipient_id WHERE b.recipient_id=? ORDER BY b.member_id`, uid)
	if err != nil {
		httpjson.Error(w, 500, "Couldn't load offers")
		return
	}
	defer rows.Close()
	offers := []map[string]string{}
	for rows.Next() {
		var member, blob, notes string
		if rows.Scan(&member, &blob, &notes) != nil {
			httpjson.Error(w, 500, "Couldn't load offers")
			return
		}
		offers = append(offers, map[string]string{"member_id": member, "blob": blob, "notes": notes})
	}
	if rows.Err() != nil {
		httpjson.Error(w, 500, "Couldn't load offers")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	httpjson.Write(w, 200, map[string]any{"offers": offers})
}
func (s *Server) postContributionNotes(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token  string            `json:"token"`
		Member string            `json:"member_id"`
		Blobs  map[string]string `json:"blobs"`
	}
	if json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&req) != nil {
		httpjson.Error(w, 400, "Invalid follow-up")
		return
	}
	if _, ok := s.tierAdmin(w, req.Token); !ok {
		return
	}
	if len(req.Blobs) == 0 || len(req.Blobs) > 100 {
		httpjson.Error(w, 400, "Invalid recipients")
		return
	}
	var count int
	if s.db.sql.QueryRow(`SELECT count(*) FROM contribution_blobs WHERE member_id=?`, req.Member).Scan(&count) != nil || count == 0 {
		httpjson.Error(w, 404, "Offer not found")
		return
	}
	for recipient, blob := range req.Blobs {
		if s.db.userRole(recipient) != "admin" || len(blob) == 0 || len(blob) > 32<<10 {
			httpjson.Error(w, 400, "Follow-up is for organisers only")
			return
		}
	}
	tx, err := s.db.sql.Begin()
	if err != nil {
		httpjson.Error(w, 500, "Couldn't save follow-up")
		return
	}
	defer tx.Rollback()
	for recipient, blob := range req.Blobs {
		if _, err = tx.Exec(`INSERT INTO contribution_notes(member_id,recipient_id,blob) VALUES(?,?,?) ON CONFLICT(member_id,recipient_id) DO UPDATE SET blob=excluded.blob`, req.Member, recipient, blob); err != nil {
			httpjson.Error(w, 500, "Couldn't save follow-up")
			return
		}
	}
	if tx.Commit() != nil {
		httpjson.Error(w, 500, "Couldn't save follow-up")
		return
	}
	httpjson.Write(w, 200, map[string]any{"ok": true})
}
