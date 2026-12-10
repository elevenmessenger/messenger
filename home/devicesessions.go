// 🤖 Device sessions — removing a device from "Your devices" STICKS (Paul's
// option B, 2026-10-03; docs/accounts-and-recovery.md § Removing a device).
//
// Before this, Remove only dropped the device's wrap from the vault header:
// the removed browser or app stayed signed in to home, and a native that
// kept the DEK in its keychain would quietly add its wrap straight back on
// its next launch. Now removal does three things:
//
//  1. the remover drops the wrap AND records an encrypted tombstone inside
//     the vault (obj.removedDevices — clients, never this server, read it);
//  2. the remover asks this server to revoke the removed device's link
//     tokens (below);
//  3. the removed device, on its next call here, gets a 401 carrying
//     X-Eleven-Session: removed — and deletes its device key and cached DEK,
//     signs out of home, and needs approving again to come back.
//
// How the server knows which tokens are that device's, without learning
// anything it could use: every unlocked device derives, from the vault DEK
// and its own device id,
//
//	revokeKey = SHA-256("eleven-home-device-revoke-v1" ‖ DEK ‖ deviceId)
//	tag       = SHA-256("eleven-home-device-tag-v1" ‖ revokeKey)
//
// and binds its link token to `tag` (POST /api/device-session). The remover —
// also holding the DEK — derives the removed device's revokeKey and presents
// it (POST /api/device-session/revoke); the server hashes it to the tag and
// revokes the account's tokens bound to it. So:
//
//   - the server stores one opaque 32-byte tag per link token. It groups that
//     device's sessions (new metadata, documented) but is not the device id,
//     can't be linked to a keys-map entry, and reveals nothing about content;
//   - revoking needs the DEK (to derive revokeKey), not just a link token — a
//     stolen link token alone still can't sign anyone else out (the old
//     "a stolen link token must never reduce access" line holds for this);
//   - a compromised server learns, at removal time, a revokeKey for a device
//     it is told was removed: a one-way hash of the DEK, useless without it.
//
// This is not cryptographic revocation: a removed device that copied the DEK
// can still open blobs sealed under it until the DEK rotates (option C, a
// separate follow-up). It signs the device out and makes the apps forget.

package main

import (
	"crypto/sha256"
	"encoding/base64"
	"net/http"
	"time"
)

// sessionRemovedHeader marks a 401 whose token was revoked by a device
// removal — the one signal that tells a removed device to forget its key.
const sessionRemovedHeader = "X-Eleven-Session"

// deviceTagFor hashes a presented revokeKey to the tag devices bind.
func deviceTagFor(revokeKey []byte) string {
	h := sha256.New()
	h.Write([]byte("eleven-home-device-tag-v1"))
	h.Write(revokeKey)
	return base64.RawURLEncoding.EncodeToString(h.Sum(nil))
}

// validTag accepts a base64url SHA-256 (what deviceTagFor produces).
func validTag(s string) bool {
	b, ok := b64u(s)
	return ok && len(b) == 32
}

// deviceSessionBind (POST /api/device-session {tag}): this link token belongs
// to the device whose tag this is. Idempotent; a new tag replaces the old
// one (the DEK rotated). Link-token auth — binding can only ever make the
// caller's OWN token revocable.
func (s *Server) deviceSessionBind(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Tag string `json:"tag"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	if !validTag(body.Tag) {
		http.Error(w, "bad tag", http.StatusBadRequest)
		return
	}
	if err := s.store.bindLinkTokenTag(uid, hashToken(bearerToken(r)), body.Tag); err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// deviceSessionRevoke (POST /api/device-session/revoke {key}): sign a removed
// device out — every one of this account's link tokens bound to
// tag(key). Only the caller's account is ever touched, and the key can only
// be derived with the DEK. Answers how many sessions went (0 = the device was
// never bound, e.g. an older build — its vault tombstone still stands).
func (s *Server) deviceSessionRevoke(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var body struct {
		Key string `json:"key"`
	}
	if !decodeApprovalBody(w, r, &body) {
		return
	}
	key, ok := b64u(body.Key)
	if !ok || len(key) != 32 {
		http.Error(w, "bad key", http.StatusBadRequest)
		return
	}
	revoked, err := s.store.revokeTaggedTokens(uid, deviceTagFor(key), time.Now())
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	s.forgetRevoked(revoked)
	writeJSON(w, http.StatusOK, map[string]any{"revoked": len(revoked)})
}

// forgetRevoked drops in-memory state keyed by revoked tokens — today the
// approval relay's short auth cache, so a revoked device can't keep polling
// on a cached identity for its remaining seconds.
func (s *Server) forgetRevoked(hashes []string) {
	if len(hashes) == 0 || s.approvals == nil {
		return
	}
	a := s.approvals
	a.mu.Lock()
	for _, h := range hashes {
		delete(a.auth, h)
	}
	a.mu.Unlock()
}

// sessionSignals wraps every route: when a request carrying a bearer token is
// answered 401 and that token was revoked by a device removal, the 401 gains
// X-Eleven-Session: removed. The check runs only on refused requests, so the
// happy path pays nothing.
func (s *Server) sessionSignals(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if bearerToken(r) == "" {
			next.ServeHTTP(w, r)
			return
		}
		next.ServeHTTP(&signalWriter{ResponseWriter: w, s: s, r: r}, r)
	})
}

type signalWriter struct {
	http.ResponseWriter
	s     *Server
	r     *http.Request
	wrote bool
}

func (w *signalWriter) WriteHeader(code int) {
	if !w.wrote && code == http.StatusUnauthorized &&
		w.s.store.linkTokenRevoked(hashToken(bearerToken(w.r))) {
		w.Header().Set(sessionRemovedHeader, "removed")
	}
	w.wrote = true
	w.ResponseWriter.WriteHeader(code)
}

func (w *signalWriter) Write(b []byte) (int, error) {
	if !w.wrote {
		w.WriteHeader(http.StatusOK)
	}
	return w.ResponseWriter.Write(b)
}
