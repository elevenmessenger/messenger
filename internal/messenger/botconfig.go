package messenger

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"

	"lchat/internal/httpjson"
)

// 🤖 A bot's settings: what its sidecar reads and says about itself, and what an
// admin changes. The columns are in db.go (bot_configs).

// getBotConfig returns the caller's own agent config. The sidecar fetches this
// with its device token to pick up console-managed model/prompt/docs; it's scoped
// to the caller's user, so a bot only ever reads its own config.
func (s *Server) getBotConfig(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if !s.tokenOK(token) {
		httpjson.Error(w, http.StatusForbidden, "invalid invite")
		return
	}
	uid, ok := s.db.deviceTokenUser(token)
	if !ok {
		httpjson.Write(w, http.StatusOK, BotConfig{AIEnabled: s.db.aiEnabled()})
		return
	}
	c, _, err := s.db.botConfig(uid)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	c.AIEnabled = s.db.aiEnabled()
	httpjson.Write(w, http.StatusOK, c)
}

// declareBotKind lets a sidecar self-report its identity's kind — "ai" (LLM-backed:
// what it reads is sent to a model provider) or "bot" (deterministic: nothing
// leaves the server). Authed by the bot's OWN device token, not the admin token:
// it can only set its own kind, and only for an agent. This is why Eleven can
// badge BOT when it runs commands-only and AI once its model brain is live —
// the sidecar knows which, and the badge follows the truth.
func (s *Server) declareBotKind(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
		Kind  string `json:"kind"`
		// Models is the sidecar's model catalog (an "ai" declaration only): the
		// provider's name and the models an admin can pick for a bot. Operator
		// config, not content; the admin console renders it as text.
		Models *aiModelCatalog `json:"models"`
	}
	if json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	if !s.tokenOK(body.Token) {
		httpjson.Error(w, http.StatusForbidden, "not a member")
		return
	}
	uid, ok := s.db.deviceTokenUser(body.Token)
	if !ok || !s.db.isAgent(uid) {
		httpjson.Error(w, http.StatusBadRequest, "not a bot")
		return
	}
	if body.Kind != "ai" && body.Kind != "bot" {
		httpjson.Error(w, http.StatusBadRequest, "bad kind")
		return
	}
	if err := s.db.setBotKind(uid, body.Kind); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	// The badge follows the truth even when the catalog is refused.
	if body.Models != nil && !body.Models.valid() {
		httpjson.Error(w, http.StatusBadRequest, "bad models")
		return
	}
	if body.Models != nil {
		if err := s.db.setAIModels(*body.Models); err != nil {
			httpjson.Error(w, http.StatusInternalServerError, "db error")
			return
		}
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// getAdminBotConfig returns a bot's full console-managed config (persona,
// model, docs + Helpers-catalog metadata) so the admin can edit it after
// creation. 400s for a non-agent — people don't have bot config.
func (s *Server) getAdminBotConfig(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	if !s.db.isAgent(id) {
		httpjson.Error(w, http.StatusBadRequest, "not a bot")
		return
	}
	c, _, err := s.db.fullBotConfig(id) // ok=false → zero-value config, still editable
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	httpjson.Write(w, http.StatusOK, c)
}

// setAdminBotConfig updates a bot's config in place. A sidecar only reads its
// config when it connects, which can be a day apart, so when what it's told has
// changed its connection is closed: it's back within seconds with the new ones.
// Catalog changes (description/availability) show in rosters by themselves.
func (s *Server) setAdminBotConfig(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	if !s.db.isAgent(id) {
		httpjson.Error(w, http.StatusBadRequest, "not a bot")
		return
	}
	var body FullBotConfig
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	if len(body.Description) > 300 {
		httpjson.Error(w, http.StatusBadRequest, "description too long")
		return
	}
	if body.Listen != "" && body.Listen != "mention" && body.Listen != "name" {
		httpjson.Error(w, http.StatusBadRequest, "bad listen")
		return
	}
	if len(body.Welcome) > 2000 {
		httpjson.Error(w, http.StatusBadRequest, "welcome too long")
		return
	}
	was, _, err := s.db.botConfig(id)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if err := s.db.setBotConfig(id, body.Model, body.SystemPrompt, body.Docs, body.Listen, strings.TrimSpace(body.Description), body.Available); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	// Welcome text is a narrow upsert (see setBotWelcome) so it composes with the
	// config write above without widening setBotConfig's signature.
	if err := s.db.setBotWelcome(id, strings.TrimSpace(body.Welcome)); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if now, _, err := s.db.botConfig(id); err != nil || now != was {
		s.hub.dropUser(id)
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// setAIEnabled is the space's "AI replies" switch. The bots read it when they
// connect, like the rest of their config, so a flip closes their connections.
func (s *Server) setAIEnabled(on bool) error {
	was := s.db.aiEnabled()
	if err := s.db.setAIEnabled(on); err != nil || on == was {
		return err
	}
	bots, err := s.db.agentIDs()
	if err != nil {
		return err
	}
	s.hub.drop(func(c *client) bool { return bots[c.userID] })
	return nil
}

func (db *DB) agentIDs() (map[string]bool, error) {
	rows, err := db.sql.Query("SELECT id FROM users WHERE COALESCE(is_agent, 0) = 1")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	ids := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids[id] = true
	}
	return ids, rows.Err()
}
