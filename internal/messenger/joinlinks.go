package messenger

// Open join links (docs/open-join-links.md): reusable "ask to join" links.
//
// The link grants the right to ASK, never the ability to decrypt. A joiner
// knocks with a fresh public key plus their name and note sealed to each
// admin, and gets a pending token that can only poll its own status. An admin
// approving is a roster change, not a key handover: the server creates the
// member (re-using the pending token's hash as their device token), and the
// instance key reaches them the way it reaches every new member — a holder's
// client wraps it to any keyed member who lacks a copy (grantInstanceKeyTo in
// shell.js). No key ever passes through here.

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"lchat/internal/apns"
	"lchat/internal/httpjson"
)

// Queue ceilings: past these a link (or the space) stops taking knocks until
// an admin works through the queue. Generous for a real sign-up surge, small
// enough that a flood can't bloat the database.
const (
	maxPendingPerLink  = 100
	maxPendingPerSpace = 500
	maxJoinLinkLabel   = 80
)

// knockBucket is the per-IP rate-limit key. The router SetXForwarded()s every
// request after Go's proxy strips the inbound forwarding headers, so the LAST
// X-Forwarded-For entry is the hop nearest us and can't be forged by the
// client. IPv6 buckets per /56, because rotating inside one delegation is free.
//
// On Carloku this holds across hops too: the CARLOS edge sends a one-element
// chain and restores the client's on a verified mesh hop, so the last element
// is always the visitor. The legacy router fleet doesn't — its mesh and
// tunnel hops re-stamp the header with their own peer, so knocks reaching a
// space that way share one bucket. That fleet is being retired rather than
// fixed (docs/carlos-deploy.md), and the per-link brake still holds there.
func knockBucket(r *http.Request) string {
	ip := ""
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		parts := strings.Split(xff, ",")
		ip = strings.TrimSpace(parts[len(parts)-1])
	} else if h, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		ip = h
	} else {
		ip = r.RemoteAddr
	}
	if addr := net.ParseIP(ip); addr != nil && addr.To4() == nil {
		return addr.Mask(net.CIDRMask(56, 128)).String()
	}
	return ip
}

// joinLinkAdmins lists the admins a knock's intro is sealed to: those with a
// public key (an admin who hasn't keyed yet can't open anything). Bots are
// never admins in practice; the role check is the authority.
func (s *Server) joinLinkAdmins() ([]map[string]string, error) {
	ids, err := s.db.adminUserIDs()
	if err != nil {
		return nil, err
	}
	out := []map[string]string{}
	for _, id := range ids {
		if pk := s.db.userPublicKey(id); pk != "" {
			out = append(out, map[string]string{"user_id": id, "public_key": pk})
		}
	}
	return out, nil
}

// getJoinLinkHandler is the join page's first read: whether the link can take
// a knock, the branding a link-holder may see, and the admin public keys to
// seal the intro to. Public by design — a link id is a handle, not a secret.
func (s *Server) getJoinLinkHandler(w http.ResponseWriter, r *http.Request) {
	l, found, err := s.db.getJoinLink(r.PathValue("id"))
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if !found {
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": false, "reason": "closed"})
		return
	}
	if why := l.closedReason(time.Now().Unix()); why != "" {
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": false, "reason": why})
		return
	}
	admins, err := s.joinLinkAdmins()
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if len(admins) == 0 {
		// Nobody could read the intro, so nobody could approve it.
		httpjson.Write(w, http.StatusOK, map[string]any{"ok": false, "reason": "closed"})
		return
	}
	mode, seatsFull := s.effectiveApproval(l)
	resp := map[string]any{"ok": true, "admins": admins, "approval": mode, "seats_full": seatsFull}
	s.addInviteBranding(resp)
	httpjson.Write(w, http.StatusOK, resp)
}

// knockJoinLink records a request to join. The body is the joiner's public key
// and their intro sealed once per admin; the reply carries the pending token,
// which is shown exactly once (only its hash is stored).
func (s *Server) knockJoinLink(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PublicKey string `json:"public_key"`
		Blobs     []struct {
			AdminID string `json:"admin_id"`
			Blob    string `json:"blob"`
		} `json:"blobs"`
	}
	r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	linkID := r.PathValue("id")
	l, found, err := s.db.getJoinLink(linkID)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if !found || l.closedReason(time.Now().Unix()) != "" {
		httpjson.Error(w, http.StatusGone, "this link isn't taking requests")
		return
	}
	// Brakes before any write: per IP, then per link.
	if !s.brake().knocksIP.Allow(knockBucket(r)) || !s.brake().knocksLink.Allow(linkID) {
		httpjson.Error(w, http.StatusTooManyRequests, "too many requests — try again later")
		return
	}
	if body.PublicKey == "" || len(body.PublicKey) > 500 {
		httpjson.Error(w, http.StatusBadRequest, "bad public key")
		return
	}
	// A banned key never reaches the queue (setPubkey would refuse it later
	// anyway; refusing here keeps it out of admins' sight entirely).
	if s.db.keyBanned(body.PublicKey) {
		httpjson.Error(w, http.StatusForbidden, "not a member")
		return
	}
	if s.db.joinKeyInUse(body.PublicKey) {
		httpjson.Error(w, http.StatusConflict, "already requested")
		return
	}
	// Every intro must be addressed to a current admin, and there must be at
	// least one — a request nobody can read helps no one.
	if len(body.Blobs) == 0 || len(body.Blobs) > 32 {
		httpjson.Error(w, http.StatusBadRequest, "bad blobs")
		return
	}
	blobs := map[string]string{}
	for _, b := range body.Blobs {
		if b.Blob == "" || len(b.Blob) > 16*1024 || s.db.userRole(b.AdminID) != "admin" {
			httpjson.Error(w, http.StatusBadRequest, "bad blobs")
			return
		}
		blobs[b.AdminID] = b.Blob
	}
	s.db.purgeJoinRequests()
	if s.db.pendingJoinRequests(linkID) >= maxPendingPerLink || s.db.pendingJoinRequests("") >= maxPendingPerSpace {
		httpjson.Error(w, http.StatusTooManyRequests, "this space has too many pending requests — try again later")
		return
	}
	id, tok, err := s.db.createJoinRequest(linkID, body.PublicKey, blobs)
	if err != nil && strings.Contains(err.Error(), "UNIQUE") {
		// Lost a race with an identical knock (join_requests_pending_key).
		httpjson.Error(w, http.StatusConflict, "already requested")
		return
	}
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	// An "anyone with the link" link lets them straight in (joinauto.go); the
	// joiner's page reads approved on its first poll. Otherwise, or when the
	// seats are full or no bot can hand over the key, it's an ordinary request.
	if l.Approval == "auto" {
		if uid, ok := s.autoApprove(l, id); ok {
			httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "id": id, "token": tok, "status": "approved", "user_id": uid})
			return
		}
	}
	s.notifyAdmins(map[string]any{"type": "join_requested", "request_id": id})
	// …and admins who aren't in the app right now (push), throttled.
	go s.pushJoinNotice()
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "id": id, "token": tok, "status": "pending"})
}

// joinRequestStatusHandler answers the joiner's poll. Once approved, the same
// token is a working device token and the client carries on as a fresh
// member (publish name, wait for the instance key). Declines are told plainly
// and generically — no who, no why.
func (s *Server) joinRequestStatusHandler(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	if token == "" {
		httpjson.Error(w, http.StatusBadRequest, "missing token")
		return
	}
	status, uid, ok := s.db.joinRequestStatus(token)
	if !ok {
		httpjson.Error(w, http.StatusNotFound, "no such request")
		return
	}
	resp := map[string]any{"status": status}
	if status == "approved" {
		resp["user_id"] = uid
	}
	httpjson.Write(w, http.StatusOK, resp)
}

// notifyAdmins nudges admins' live clients so the queue updates without a
// reload. Keyless metadata only, like report_filed.
func (s *Server) notifyAdmins(msg map[string]any) {
	admins, _ := s.db.adminUserIDs()
	if len(admins) == 0 {
		return
	}
	set := map[string]bool{}
	for _, a := range admins {
		set[a] = true
	}
	out, _ := json.Marshal(msg)
	s.hub.broadcast <- outbound{members: set, data: out}
}

// ---- admin side ------------------------------------------------------------

func (s *Server) adminJoinLinks(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	links, err := s.db.listJoinLinks()
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	recent, err := s.db.recentLinkJoins(time.Now().Add(-7 * 24 * time.Hour).Unix())
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	resp := map[string]any{"links": links, "recent": recent, "auto_blocked": s.autoJoinBlocked()}
	if paid, used := s.seatUse(); paid > 0 {
		resp["seats"] = map[string]int{"paid": paid, "used": used}
	}
	httpjson.Write(w, http.StatusOK, resp)
}

// joinLinkPolicy is the editable part of a link. Pointers so an update can
// touch one field without restating the rest.
type joinLinkPolicy struct {
	Label     *string `json:"label"`
	ExpiresAt *int64  `json:"expires_at"`
	MaxJoins  *int    `json:"max_joins"`
	Paused    *bool   `json:"paused"`
	Approval  *string `json:"approval"` // "manual" or "auto" (joinauto.go)
}

// apply validates and folds the policy into l, or returns the message for a
// 400. Validating everything before writing anything means a rejected update
// never half-applies.
func (p joinLinkPolicy) apply(l *JoinLink) string {
	if p.Label != nil {
		label := strings.TrimSpace(*p.Label)
		if label == "" || len([]rune(label)) > maxJoinLinkLabel {
			return "label must be 1–80 characters"
		}
		l.Label = label
	}
	if p.ExpiresAt != nil {
		if *p.ExpiresAt < 0 {
			return "bad expires_at"
		}
		l.ExpiresAt = *p.ExpiresAt
	}
	if p.MaxJoins != nil {
		if *p.MaxJoins < 0 {
			return "bad max_joins"
		}
		l.MaxJoins = *p.MaxJoins
	}
	if p.Paused != nil {
		l.Paused = *p.Paused
	}
	if p.Approval != nil {
		if *p.Approval != "manual" && *p.Approval != "auto" {
			return "approval must be manual or auto"
		}
		l.Approval = *p.Approval
	}
	return ""
}

func (s *Server) adminCreateJoinLink(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	var body joinLinkPolicy
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	if body.Label == nil {
		httpjson.Error(w, http.StatusBadRequest, "label must be 1–80 characters")
		return
	}
	l := JoinLink{Approval: "manual"}
	if msg := body.apply(&l); msg != "" {
		httpjson.Error(w, http.StatusBadRequest, msg)
		return
	}
	if !s.autoAllowed(w, l.Approval) {
		return
	}
	actor := s.adminActor(r)
	id, err := s.db.createJoinLink(l.Label, actor, l.ExpiresAt, l.MaxJoins, l.Approval)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	s.db.addAudit(actor, "joinlink.created", "", "", "", id)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "id": id})
}

func (s *Server) adminUpdateJoinLink(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	var body joinLinkPolicy
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	l, found, err := s.db.getJoinLink(r.PathValue("id"))
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if !found || l.RevokedAt != 0 {
		httpjson.Error(w, http.StatusNotFound, "no such link")
		return
	}
	was, wasMode := l.Paused, l.Approval
	if msg := body.apply(&l); msg != "" {
		httpjson.Error(w, http.StatusBadRequest, msg)
		return
	}
	if l.Approval != wasMode && !s.autoAllowed(w, l.Approval) {
		return
	}
	if err := s.db.updateJoinLink(l); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	// Pausing a link is the per-source panic lever during a spam wave, so its
	// flips get a paper trail like the member-invite switch.
	if was != l.Paused {
		act := "joinlink.resumed"
		if l.Paused {
			act = "joinlink.paused"
		}
		s.db.addAudit(s.adminActor(r), act, "", "", "", l.ID)
	}
	if l.Approval != wasMode {
		s.db.addAudit(s.adminActor(r), "joinlink.approval."+l.Approval, "", "", "", l.ID)
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) adminRevokeJoinLink(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	ok, err := s.db.revokeJoinLink(id)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if !ok {
		httpjson.Error(w, http.StatusNotFound, "no such link")
		return
	}
	s.db.addAudit(s.adminActor(r), "joinlink.revoked", "", "", "", id)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) adminRotateJoinLink(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	actor := s.adminActor(r)
	newID, ok, err := s.db.rotateJoinLink(id, actor)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if !ok {
		httpjson.Error(w, http.StatusNotFound, "no such link")
		return
	}
	s.db.addAudit(actor, "joinlink.rotated", "", "", "", id+" → "+newID)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "id": newID})
}

// adminJoinRequests lists the pending queue. Like the reports queue, each row
// carries the CALLER's sealed intro; the break-glass console token sees
// metadata only, by construction.
func (s *Server) adminJoinRequests(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	s.db.purgeJoinRequests()
	reqs, err := s.db.listJoinRequests(s.adminActor(r))
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"requests": reqs})
}

// adminApproveJoinRequest lets a knocker in. Manual approval overrides the
// link's state on purpose: a request queued before a link was revoked, paused,
// or filled is still the admin's call.
func (s *Server) adminApproveJoinRequest(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	actor := s.adminActor(r)
	uid, pub, err := s.db.approveJoinRequest(id, actor)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		httpjson.Error(w, http.StatusNotFound, "no such request")
		return
	case errors.Is(err, errJoinDecided):
		httpjson.Error(w, http.StatusConflict, "already decided")
		return
	case errors.Is(err, errJoinBanned):
		httpjson.Error(w, http.StatusConflict, "this person is banned")
		return
	case errors.Is(err, errJoinKeyTaken):
		httpjson.Error(w, http.StatusConflict, "this key already belongs to a member")
		return
	case err != nil:
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	s.afterJoinApproved(id, uid, pub, actor)
	// The new member's public key goes back to the approving admin's client,
	// which wraps the instance key to it straight away. Holders only grant to
	// people in their own roster (connections), and a link joiner may share no
	// thread with anyone yet — the approver is the one device sure to act.
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "user_id": uid, "public_key": pub})
}

func (s *Server) adminDeclineJoinRequest(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	id := r.PathValue("id")
	err := s.db.declineJoinRequest(id, s.adminActor(r))
	switch {
	case errors.Is(err, sql.ErrNoRows):
		httpjson.Error(w, http.StatusNotFound, "no such request")
		return
	case errors.Is(err, errJoinDecided):
		httpjson.Error(w, http.StatusConflict, "already decided")
		return
	case err != nil:
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	s.db.addAudit(s.adminActor(r), "join.declined", "", "", "", id)
	s.notifyAdmins(map[string]any{"type": "join_request_decided", "request_id": id})
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// joinPushCooldown: one push per quiet window however many people knock — a
// link shared in a newsletter can draw a burst, and every knock shouldn't be a
// buzz. In-memory, like the report throttle: the queue is the durable record.
const joinPushCooldown = 15 * time.Minute

// pushJoinNotice tells the admins' away devices that someone asked to join.
// Server-composed and content-free: the joiner's name and note are sealed to
// the admins, so the push says only that a request is waiting (and how many).
// Returns false when throttled.
func (s *Server) pushJoinNotice() bool {
	if !s.joinPush.requests.take(joinPushCooldown) {
		return false
	}

	admins, err := s.db.adminUserIDs()
	if err != nil || len(admins) == 0 {
		return true // throttle consumed; nobody to tell
	}
	recipients := make(map[string]bool, len(admins))
	for _, id := range admins {
		recipients[id] = true
	}
	title, body := joinNoticeText(s.db.getGroupName(), s.db.pendingJoinRequests(""))
	payload, _ := json.Marshal(map[string]any{"joinreq": true, "title": title, "body": body})
	sent := s.sendToRecipients(payload, "joinreq", "", false, recipients)
	sent += s.apnsAnnounce(apns.Alert{Title: title, Body: body, Kind: apns.KindJoin}, recipients)
	log.Printf("join links: notified admins (%d subscription(s))", sent)
	return true
}

// joinNoticeText is the push's wording, split out to test the plural.
func joinNoticeText(space string, pending int) (title, body string) {
	title = "Someone asked to join " + space
	body = "Open the Admin app to let them in."
	if pending > 1 {
		title = "People asked to join " + space
		body = fmt.Sprintf("%s people are waiting. Open the Admin app to let them in.", groupThousands(pending))
	}
	return title, body
}

// groupThousands renders 1204 as "1,204" (CLAUDE.md: numbers localise). The
// server has no reader locale; the comma is the app's default.
func groupThousands(n int) string {
	s := strconv.Itoa(n)
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}
