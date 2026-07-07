package main

// Member-made bots: identities on demand. POST /api/agents lets a VETTED
// agent (one the admin already exposed in the Helpers catalog — in practice
// the sidecar hosting Eleven/Claude) self-provision a fresh bot identity on a
// member's behalf, behind an admin toggle and a per-owner quota. This is the
// only substantive server surface the whole member-bots design adds: the new
// bot is an ordinary E2EE member from its first breath — its keypair is
// generated in the sidecar (the public key arrives in the request; the server
// never sees a private key), its threads are wrapped client-side like
// everyone's, and its behaviour (the charter) lives encrypted in its DM.
//
// The invite machinery isn't reused because it exists to ship secrets to
// ANOTHER party; here the minter and the claimer are the same sidecar
// process, so mint→claim collapses into one call that returns a device token.

import (
	"encoding/json"
	"log"
	"net/http"
	"strings"
	"time"
)

// defaultMemberBotQuota bounds how many bots one member may own. A governance
// dial (docs/bots.md § Governance); the admin console can grow it later.
const defaultMemberBotQuota = 3

// reservedBotLabels can never be claimed by a member bot — they're the
// standard trio every instance may run.
var reservedBotLabels = map[string]bool{"claude": true, "eleven": true, "announcer": true}

// memberBotsEnabled is the admin toggle (default OFF, like user invites).
func (db *DB) memberBotsEnabled() bool {
	v, ok, _ := db.getConfig("member_bots_enabled")
	return ok && v == "1"
}

func (db *DB) setMemberBotsEnabled(on bool) error {
	v := "0"
	if on {
		v = "1"
	}
	return db.setConfig("member_bots_enabled", v)
}

// postAgent mints a member bot: {token, label, owner_user_id, public_key} →
// {user_id, device_token}. The caller must be a vetted agent — minting stays
// inside the sidecar the admin already runs, never open to arbitrary members.
func (s *Server) postAgent(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token       string `json:"token"`
		Label       string `json:"label"`
		OwnerUserID string `json:"owner_user_id"`
		PublicKey   string `json:"public_key"`
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	if !s.tokenOK(body.Token) {
		httpError(w, http.StatusForbidden, "invalid token")
		return
	}
	callerID, _ := s.db.deviceTokenUser(body.Token)
	if !s.db.isVettedAgent(callerID) {
		httpError(w, http.StatusForbidden, "only a vetted agent may mint bots")
		return
	}
	if !s.db.memberBotsEnabled() {
		httpError(w, http.StatusForbidden, "member bots are not enabled on this space")
		return
	}
	label := strings.TrimSpace(body.Label)
	if label == "" || len(label) > 60 {
		httpError(w, http.StatusBadRequest, "bad label")
		return
	}
	if body.PublicKey == "" || len(body.PublicKey) > 500 {
		httpError(w, http.StatusBadRequest, "bad public key")
		return
	}
	// The owner must be a real person on this instance: quotas and the
	// admin's "whose bot is this?" view both hang off this attribution
	// (plaintext, but it's social graph — the class the server already sees).
	if body.OwnerUserID == "" || !s.db.userExists(body.OwnerUserID) {
		httpError(w, http.StatusBadRequest, "unknown owner")
		return
	}
	if s.db.isAgentUser(body.OwnerUserID) {
		httpError(w, http.StatusBadRequest, "a bot cannot own bots")
		return
	}
	if reservedBotLabels[strings.ToLower(label)] || s.db.agentLabelTaken(label) {
		httpError(w, http.StatusConflict, "that name is taken")
		return
	}
	if s.db.memberBotCount(body.OwnerUserID) >= defaultMemberBotQuota {
		httpError(w, http.StatusTooManyRequests, "bot quota reached")
		return
	}
	userID, token, err := s.db.createMemberAgent(label, body.OwnerUserID, body.PublicKey)
	if err != nil {
		log.Println("create member agent:", err)
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"user_id": userID, "device_token": token})
}

// deleteAgent removes a member bot — the owner (any of their devices) or the
// admin. Revokes its device tokens, drops its memberships and sole-member
// threads, and cancels its pending schedules; messages it posted stay (they
// are part of other members' history, like a removed person's).
func (s *Server) deleteAgent(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	owner, isBot := s.db.memberAgentOwner(id)
	if !isBot {
		httpError(w, http.StatusNotFound, "no such bot")
		return
	}
	token := r.URL.Query().Get("token")
	callerID, _ := s.db.deviceTokenUser(token)
	adminOK := s.checkAdminHeader(r)
	if !adminOK && (callerID == "" || callerID != owner) {
		httpError(w, http.StatusForbidden, "not your bot")
		return
	}
	if err := s.db.deleteMemberAgent(id); err != nil {
		log.Println("delete member agent:", err)
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// checkAdminHeader is requireAdmin without writing the error (for endpoints
// where member auth is the other accepted path).
func (s *Server) checkAdminHeader(r *http.Request) bool {
	h := r.Header.Get("Authorization")
	const p = "Bearer "
	if !strings.HasPrefix(h, p) {
		return false
	}
	tok := strings.TrimSpace(h[len(p):])
	if s.db.checkAdmin(tok) {
		return true
	}
	if uid, ok := s.db.deviceTokenUser(tok); ok {
		return s.db.userRole(uid) == "admin"
	}
	return false
}

// ---- admin oversight -------------------------------------------------------

// MemberBot is the admin console's view of one member-made bot — all
// server-visible metadata, no content (charters are ciphertext).
type MemberBot struct {
	UserID    string `json:"user_id"`
	Label     string `json:"label"`
	Owner     string `json:"owner_user_id"`
	CreatedAt int64  `json:"created_at"`
	Disabled  bool   `json:"disabled"`
	Threads   int    `json:"threads"`
	Messages  int    `json:"messages"`
}

// getAdminAgents lists every member-made bot: label, owner, activity counts,
// and the kill-switch state. Admin-token or role-admin gated.
func (s *Server) getAdminAgents(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	bots, err := s.db.listMemberBots()
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"bots": bots, "enabled": s.db.memberBotsEnabled()})
}

// setAgentEnabled is the per-bot kill switch: {enabled: false} makes every
// one of the bot's device tokens stop authenticating immediately (REST and
// the per-frame WS re-check alike); {enabled: true} restores the same
// session, so the sidecar reconnects with no re-provisioning.
func (s *Server) setAgentEnabled(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	if _, isBot := s.db.memberAgentOwner(id); !isBot {
		httpError(w, http.StatusNotFound, "no such bot")
		return
	}
	var body struct {
		Enabled *bool `json:"enabled"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil || body.Enabled == nil {
		httpError(w, http.StatusBadRequest, "bad request")
		return
	}
	if err := s.db.setUserDisabled(id, !*body.Enabled); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "enabled": *body.Enabled})
}

// ---- db helpers ----------------------------------------------------------

// isAgentUser reports whether a user id is any kind of agent.
func (db *DB) isAgentUser(userID string) bool {
	var n int
	db.sql.QueryRow("SELECT COUNT(*) FROM users WHERE id = ? AND COALESCE(is_agent, 0) = 1", userID).Scan(&n)
	return n > 0
}

// agentLabelTaken checks a proposed bot name against every existing user
// label (people's plaintext labels are cleared on join, so collisions here
// are effectively bot-vs-bot).
func (db *DB) agentLabelTaken(label string) bool {
	var n int
	db.sql.QueryRow("SELECT COUNT(*) FROM users WHERE LOWER(label) = LOWER(?)", label).Scan(&n)
	return n > 0
}

// memberBotCount counts the live bots a member owns (the quota basis).
func (db *DB) memberBotCount(ownerID string) int {
	var n int
	db.sql.QueryRow("SELECT COUNT(*) FROM users WHERE created_for = ?", ownerID).Scan(&n)
	return n
}

// memberAgentOwner returns who owns a member bot ("" and false for anything
// that isn't one — people and the standard trio can't be deleted here).
func (db *DB) memberAgentOwner(userID string) (string, bool) {
	var owner string
	err := db.sql.QueryRow(
		"SELECT created_for FROM users WHERE id = ? AND COALESCE(is_agent, 0) = 1 AND COALESCE(created_for, '') != ''",
		userID).Scan(&owner)
	if err != nil {
		return "", false
	}
	return owner, true
}

// createMemberAgent creates the bot's user row (is_agent, plaintext label,
// created_for), registers its public key, badges it, and mints its device
// token — one transaction, so a half-created bot can't exist.
func (db *DB) createMemberAgent(label, ownerID, publicKey string) (string, string, error) {
	id, err := randToken()
	if err != nil {
		return "", "", err
	}
	token, err := randToken()
	if err != nil {
		return "", "", err
	}
	now := time.Now().Unix()
	tx, err := db.sql.Begin()
	if err != nil {
		return "", "", err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(
		"INSERT INTO users(id, label, created_at, is_agent, created_for, public_key) VALUES(?, ?, ?, 1, ?, ?)",
		id, label, now, ownerID, publicKey); err != nil {
		return "", "", err
	}
	// Member bots are NOT in the Helpers catalog (available_to_members stays
	// 0): they get no vetted-agent roster read, and only their owner's threads.
	if _, err := tx.Exec(
		"INSERT INTO bot_configs(user_id, kind, updated_at) VALUES(?, 'ai', ?)", id, now); err != nil {
		return "", "", err
	}
	if _, err := tx.Exec(
		"INSERT INTO device_tokens(token_hash, user_id, label, created_at) VALUES(?, ?, 'sidecar', ?)",
		hashToken(token), id, now); err != nil {
		return "", "", err
	}
	return id, token, tx.Commit()
}

func (db *DB) setUserDisabled(userID string, disabled bool) error {
	v := 0
	if disabled {
		v = 1
	}
	_, err := db.sql.Exec("UPDATE users SET disabled = ? WHERE id = ?", v, userID)
	return err
}

func (db *DB) listMemberBots() ([]MemberBot, error) {
	rows, err := db.sql.Query(`
		SELECT u.id, u.label, u.created_for, u.created_at, COALESCE(u.disabled, 0),
		  (SELECT COUNT(*) FROM thread_members m WHERE m.user_id = u.id),
		  (SELECT COUNT(*) FROM messages msg WHERE msg.author_hash = u.id)
		FROM users u
		WHERE COALESCE(u.is_agent, 0) = 1 AND COALESCE(u.created_for, '') != ''
		ORDER BY u.created_at DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	bots := []MemberBot{}
	for rows.Next() {
		var b MemberBot
		var disabled int
		if err := rows.Scan(&b.UserID, &b.Label, &b.Owner, &b.CreatedAt, &disabled, &b.Threads, &b.Messages); err != nil {
			return nil, err
		}
		b.Disabled = disabled == 1
		bots = append(bots, b)
	}
	return bots, rows.Err()
}

// deleteMemberAgent tears a member bot down: tokens, memberships, its
// sole-member (workspace) threads + their schedules, config, user row.
func (db *DB) deleteMemberAgent(userID string) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	// Threads where the bot is the ONLY member (its self-thread workspace) go
	// entirely — nobody else can ever read them. Shared threads just lose the
	// bot's membership + key rows.
	rows, err := tx.Query(`
		SELECT thread_id FROM thread_members WHERE user_id = ?
		  AND thread_id NOT IN (SELECT thread_id FROM thread_members WHERE user_id != ?)`, userID, userID)
	if err != nil {
		return err
	}
	var solo []string
	for rows.Next() {
		var id string
		if rows.Scan(&id) == nil {
			solo = append(solo, id)
		}
	}
	rows.Close()
	for _, tid := range solo {
		for _, q := range []string{
			"DELETE FROM scheduled_messages WHERE thread_id = ?",
			"DELETE FROM thread_state WHERE thread_id = ?",
			"DELETE FROM messages WHERE thread_id = ?",
			"DELETE FROM threads WHERE id = ?",
		} {
			if _, err := tx.Exec(q, tid); err != nil {
				return err
			}
		}
	}
	for _, q := range []string{
		"DELETE FROM thread_keys WHERE user_id = ?",
		"DELETE FROM thread_members WHERE user_id = ?",
		"DELETE FROM device_tokens WHERE user_id = ?",
		"DELETE FROM bot_configs WHERE user_id = ?",
		"DELETE FROM users WHERE id = ?",
	} {
		if _, err := tx.Exec(q, userID); err != nil {
			return err
		}
	}
	return tx.Commit()
}
