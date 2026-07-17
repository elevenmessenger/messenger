package main

// 🤖 Team management surfaces — everything an admin points and clicks at:
// mailboxes (create/rename/default/membership, and the inbox scoping they
// exist for), account addresses, member profiles (name + sealed signature +
// sealed avatar), and the gravatar fallback proxy. The proxy exists because
// the app's CSP pins images to 'self': the server fetches gravatar once per
// address per day (it already knows every address — no new knowledge), caches
// the answer including misses, and the browser falls back to initials on 404.

import (
	"crypto/md5"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// ---- mailboxes -----------------------------------------------------------------

// accessibleMailboxIDs is Jelly's accessible_mailboxes: admins and owners see
// every mailbox; members see the ones they belong to.
func (s *Server) accessibleMailboxIDs(m *Member) []int64 {
	ids := []int64{}
	if m.Role == "admin" || m.Role == "owner" {
		r, err := s.db.Query(`SELECT id FROM mailboxes`)
		if err != nil {
			return ids
		}
		defer r.Close()
		for r.Next() {
			var id int64
			r.Scan(&id)
			ids = append(ids, id)
		}
		return ids
	}
	r, err := s.db.Query(`SELECT mailbox_id FROM mailbox_memberships WHERE member_id=?`, m.ID)
	if err != nil {
		return ids
	}
	defer r.Close()
	for r.Next() {
		var id int64
		r.Scan(&id)
		ids = append(ids, id)
	}
	return ids
}

func (s *Server) handleMailboxUpdate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name    *string `json:"name"`
		Default *bool   `json:"default"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	var exists int
	s.db.QueryRow(`SELECT COUNT(*) FROM mailboxes WHERE id=?`, id).Scan(&exists)
	if exists == 0 {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if req.Name != nil && strings.TrimSpace(*req.Name) != "" {
		s.db.Exec(`UPDATE mailboxes SET name=?, slug=? WHERE id=?`, strings.TrimSpace(*req.Name), slugify(*req.Name)+"-"+itoa64(id), id)
	}
	if req.Default != nil && *req.Default {
		// One default per team, like Jelly's partial-unique index.
		s.db.Exec(`UPDATE mailboxes SET is_default=0`)
		s.db.Exec(`UPDATE mailboxes SET is_default=1 WHERE id=?`, id)
	}
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *Server) handleMailboxMember(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		MemberID int64 `json:"member_id"`
		On       bool  `json:"on"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	if req.On {
		s.db.Exec(`INSERT OR IGNORE INTO mailbox_memberships(mailbox_id,member_id) VALUES(?,?)`, id, req.MemberID)
	} else {
		s.db.Exec(`DELETE FROM mailbox_memberships WHERE mailbox_id=? AND member_id=?`, id, req.MemberID)
	}
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}

// addMemberToDefaultMailbox is Jelly's add_to_initial_mailboxes — every new
// member starts in the team default.
func (s *Server) addMemberToDefaultMailbox(memberID int64) {
	if mb := s.defaultMailboxID(); mb != 0 {
		s.db.Exec(`INSERT OR IGNORE INTO mailbox_memberships(mailbox_id,member_id) VALUES(?,?)`, mb, memberID)
	}
}

// ---- account addresses ------------------------------------------------------------

func (s *Server) handleAccountAddressCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Email string `json:"email"`
		Name  string `json:"name"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	req.Email = strings.ToLower(strings.TrimSpace(req.Email))
	if !strings.Contains(req.Email, "@") {
		http.Error(w, "a valid address is required", http.StatusBadRequest)
		return
	}
	res, err := s.db.Exec(`INSERT INTO account_addresses(email,name) VALUES(?,?)`, req.Email, strings.TrimSpace(req.Name))
	if err != nil {
		http.Error(w, "create failed (address exists?)", http.StatusBadRequest)
		return
	}
	id, _ := res.LastInsertId()
	s.bumpBoot()
	writeJSON(w, map[string]int64{"id": id})
}

func (s *Server) handleAccountAddressUpdate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name   *string `json:"name"`
		Delete bool    `json:"delete"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	id := pathID(r)
	if req.Delete {
		var n int
		s.db.QueryRow(`SELECT COUNT(*) FROM account_addresses`).Scan(&n)
		if n <= 1 {
			http.Error(w, "a team needs at least one address", http.StatusBadRequest)
			return
		}
		s.db.Exec(`DELETE FROM account_addresses WHERE id=?`, id)
	} else if req.Name != nil {
		s.db.Exec(`UPDATE account_addresses SET name=? WHERE id=?`, strings.TrimSpace(*req.Name), id)
	}
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}

// ---- profile: name, sealed signature, sealed avatar ---------------------------------

func (s *Server) handleProfileUpdate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name            *string `json:"name"`
		SignatureSealed *string `json:"signature_sealed"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	if req.Name != nil && strings.TrimSpace(*req.Name) != "" {
		s.db.Exec(`UPDATE members SET name=? WHERE id=?`, strings.TrimSpace(*req.Name), m.ID)
	}
	if req.SignatureSealed != nil {
		s.db.Exec(`UPDATE members SET signature_sealed=? WHERE id=?`, *req.SignatureSealed, m.ID)
	}
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}

// handleAvatarUpload stores the member's avatar exactly as the browser sealed
// it — the server can render initials for nobody.
func (s *Server) handleAvatarUpload(w http.ResponseWriter, r *http.Request, m *Member) {
	sealed, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 512<<10))
	if err != nil {
		http.Error(w, "avatar too large (512 KB sealed max)", http.StatusBadRequest)
		return
	}
	if len(sealed) == 0 {
		s.db.Exec(`DELETE FROM avatars WHERE member_id=?`, m.ID)
	} else {
		s.db.Exec(`INSERT INTO avatars(member_id,sealed_bytes,updated_at) VALUES(?,?,?)
			ON CONFLICT(member_id) DO UPDATE SET sealed_bytes=excluded.sealed_bytes, updated_at=excluded.updated_at`,
			m.ID, sealed, now())
	}
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}

var gravatarBase = "https://www.gravatar.com/avatar/" // swapped by tests
const gravatarTTL = int64(24 * 60 * 60 * 1000)

// gravatarFor returns cached gravatar bytes for an address, consulting
// gravatar at most once per TTL — including remembering misses.
func (s *Server) gravatarFor(email string) []byte {
	email = strings.ToLower(strings.TrimSpace(email))
	var img []byte
	var checkedAt int64
	err := s.db.QueryRow(`SELECT image, checked_at FROM gravatar_cache WHERE email=?`, email).Scan(&img, &checkedAt)
	if err == nil && now()-checkedAt < gravatarTTL {
		return img // may be nil: a cached miss
	}
	sum := md5.Sum([]byte(email))
	url := gravatarBase + hex.EncodeToString(sum[:]) + "?d=404&s=96"
	client := &http.Client{Timeout: 5 * time.Second}
	resp, ferr := client.Get(url)
	var fresh []byte
	if ferr == nil {
		if resp.StatusCode == 200 {
			fresh, _ = io.ReadAll(io.LimitReader(resp.Body, 256<<10))
		}
		resp.Body.Close()
	} else if err == nil {
		return img // network trouble: serve the stale cache rather than thrash
	}
	s.db.Exec(`INSERT INTO gravatar_cache(email,image,checked_at) VALUES(?,?,?)
		ON CONFLICT(email) DO UPDATE SET image=excluded.image, checked_at=excluded.checked_at`,
		email, fresh, now())
	return fresh
}

// handleAvatar serves the avatar fallback chain for members ("m") and
// contacts ("c"): sealed upload (members only) → gravatar proxy → 404 (the
// client draws initials). Sealed responses carry X-Avatar-Sealed so the
// client knows to decrypt.
func (s *Server) handleAvatar(w http.ResponseWriter, r *http.Request, m *Member) {
	kind := r.PathValue("kind")
	id := pathID(r)
	var email string
	if kind == "m" {
		var sealed []byte
		if err := s.db.QueryRow(`SELECT sealed_bytes FROM avatars WHERE member_id=?`, id).Scan(&sealed); err == nil {
			w.Header().Set("Content-Type", "application/octet-stream")
			w.Header().Set("X-Avatar-Sealed", "1")
			w.Header().Set("Cache-Control", "private, max-age=300")
			w.Write(sealed)
			return
		}
		s.db.QueryRow(`SELECT email FROM members WHERE id=?`, id).Scan(&email)
	} else {
		s.db.QueryRow(`SELECT email FROM contacts WHERE id=?`, id).Scan(&email)
	}
	if email == "" {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if img := s.gravatarFor(email); len(img) > 0 {
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Cache-Control", "private, max-age=3600")
		w.Write(img)
		return
	}
	http.Error(w, "not found", http.StatusNotFound)
}

func itoa64(n int64) string { return fmt.Sprintf("%d", n) }

// ---- password sign-in ----------------------------------------------------------
// The wrapped blob is {token, priv} encrypted in the member's browser under a
// password-derived key (crypto.js wrapWithPassword) — the server stores and
// serves ciphertext it cannot open and never sees the password. The honest
// limit: anyone who can name a member's email gets one fetch of the blob to
// brute-force offline, so the KDF (PBKDF2 310k) carries the weight and the
// lookup is rate-limited to keep the endpoint from being a free oracle.

func (s *Server) handlePasswordSet(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Wrapped string `json:"wrapped"` // empty = turn password sign-in off
	}
	if !readJSON(w, r, &req) {
		return
	}
	if len(req.Wrapped) > 8192 {
		http.Error(w, "wrapped blob too large", http.StatusBadRequest)
		return
	}
	s.db.Exec(`UPDATE members SET password_wrapped=? WHERE id=?`, req.Wrapped, m.ID)
	writeJSON(w, map[string]bool{"enabled": req.Wrapped != ""})
}

const pwWindowMs, pwWindowMax = int64(60_000), 10

func (s *Server) allowPasswordAttempt(key string) bool {
	s.pwMu.Lock()
	defer s.pwMu.Unlock()
	if s.pwHits == nil {
		s.pwHits = map[string][]int64{}
	}
	cutoff := now() - pwWindowMs
	kept := s.pwHits[key][:0]
	for _, t := range s.pwHits[key] {
		if t > cutoff {
			kept = append(kept, t)
		}
	}
	if len(kept) >= pwWindowMax {
		s.pwHits[key] = kept
		return false
	}
	s.pwHits[key] = append(kept, now())
	return true
}

func (s *Server) handlePasswordLookup(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Email string `json:"email"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	email := strings.ToLower(strings.TrimSpace(req.Email))
	if email == "" {
		http.Error(w, "email required", http.StatusBadRequest)
		return
	}
	if !s.allowPasswordAttempt(email) {
		http.Error(w, "too many attempts — wait a minute", http.StatusTooManyRequests)
		return
	}
	var wrapped string
	s.db.QueryRow(`SELECT password_wrapped FROM members WHERE email=? AND active=1`, email).Scan(&wrapped)
	if wrapped == "" {
		http.Error(w, "no password sign-in for that address", http.StatusNotFound)
		return
	}
	writeJSON(w, map[string]string{"wrapped": wrapped})
}

// ---- API tokens ----------------------------------------------------------------
// An API token is a member row with kind='api': the same bearer auth, the
// same member-grade access, absent from rosters and pickers. The credential
// a consumer needs is the pair {token, team private key} — the token comes
// from here (shown once), the key from the creating admin's browser, which
// is the only place it exists. The server can hand out neither retroactively.

func (s *Server) handleAPITokenList(w http.ResponseWriter, r *http.Request, m *Member) {
	type row struct {
		ID        int64  `json:"id"`
		Name      string `json:"name"`
		Active    bool   `json:"active"`
		CreatedAt int64  `json:"created_at"`
	}
	out := []row{}
	rows, err := s.db.Query(`SELECT id,name,active,created_at FROM members WHERE kind='api' ORDER BY id`)
	if err == nil {
		defer rows.Close()
		for rows.Next() {
			var t row
			var active int
			rows.Scan(&t.ID, &t.Name, &active, &t.CreatedAt)
			t.Active = active == 1
			out = append(out, t)
		}
	}
	writeJSON(w, map[string]any{"tokens": out})
}

func (s *Server) handleAPITokenCreate(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		Name string `json:"name"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		http.Error(w, "name required", http.StatusBadRequest)
		return
	}
	tok := randomToken()
	// The synthetic address only satisfies the roster's UNIQUE email column.
	email := "api-" + randomToken()[:12] + "@tokens.invalid"
	res, err := s.db.Exec(`INSERT INTO members(name,email,role,kind,token_hash,created_at) VALUES(?,?,'member','api',?,?)`,
		name, email, hashToken(tok), now())
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	id, _ := res.LastInsertId()
	s.bumpBoot()
	// The plaintext token appears exactly once, in this response.
	writeJSON(w, map[string]any{"id": id, "name": name, "token": tok})
}

func (s *Server) handleAPITokenRevoke(w http.ResponseWriter, r *http.Request, m *Member) {
	res, _ := s.db.Exec(`UPDATE members SET active=0 WHERE id=? AND kind='api'`, pathID(r))
	if n, _ := res.RowsAffected(); n == 0 {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	s.bumpBoot()
	writeJSON(w, map[string]bool{"ok": true})
}
