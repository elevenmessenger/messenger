package main

import (
	"encoding/json"
	"net/http"
	"regexp"
)

// Connected third-party services (docs/connected-services.md).
//
// The server stores one opaque, client-encrypted credential blob per (member,
// service) and never reads it — the same trust boundary as instance_keys. A
// member seals their credential to their OWN key before storing it; actually
// *using* it is a separate, time-boxed grant the member seals to a bot. Nothing
// usable ever rests on the server, so a server compromise yields ciphertext.
const maxConnectedBytes = 16 * 1024

// Service names are our own keys, never interpolated into an outbound request,
// but keep them to a tidy slug regardless.
var serviceRE = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)

// GET /api/connected?token=  ->  {"services": ["dnsimple", ...]}
func (s *Server) listConnected(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if !s.tokenOK(token) {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	userID, _ := s.db.deviceTokenUser(token)
	services, err := s.db.listConnectedServices(userID)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	if services == nil {
		services = []string{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"services": services})
}

// GET /api/connected/{service}?token=  ->  {"service","blob","connected"}
func (s *Server) getConnected(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if !s.tokenOK(token) {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	service := r.PathValue("service")
	if !serviceRE.MatchString(service) {
		httpError(w, http.StatusBadRequest, "bad service")
		return
	}
	userID, _ := s.db.deviceTokenUser(token)
	blob, ok, err := s.db.getConnectedService(userID, service)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"service": service, "blob": blob, "connected": ok})
}

// PUT /api/connected/{service}  body {"token","blob"}  ->  {"ok":true}
func (s *Server) putConnected(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, maxConnectedBytes+4096)
	var in struct {
		Token string `json:"token"`
		Blob  string `json:"blob"`
	}
	if json.NewDecoder(r.Body).Decode(&in) != nil {
		httpError(w, http.StatusBadRequest, "bad json")
		return
	}
	if !s.tokenOK(in.Token) {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	service := r.PathValue("service")
	if !serviceRE.MatchString(service) {
		httpError(w, http.StatusBadRequest, "bad service")
		return
	}
	if in.Blob == "" || len(in.Blob) > maxConnectedBytes {
		httpError(w, http.StatusBadRequest, "bad blob")
		return
	}
	userID, _ := s.db.deviceTokenUser(in.Token)
	if err := s.db.putConnectedService(userID, service, in.Blob); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// DELETE /api/connected/{service}?token=  ->  {"ok":true}  (disconnect)
func (s *Server) deleteConnected(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if !s.tokenOK(token) {
		httpError(w, http.StatusForbidden, "invalid invite")
		return
	}
	service := r.PathValue("service")
	if !serviceRE.MatchString(service) {
		httpError(w, http.StatusBadRequest, "bad service")
		return
	}
	userID, _ := s.db.deviceTokenUser(token)
	if err := s.db.deleteConnectedService(userID, service); err != nil {
		httpError(w, http.StatusInternalServerError, "db error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
