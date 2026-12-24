package messenger

// 🤖 "Anyone with the link" (docs/open-join-links.md § Approval, slice 4).
//
// A join link whose approval is 'auto' lets a knock straight in, with no admin
// in the loop. Approving is still only a roster change: the server never holds
// a key, so the new member gets the space key from a holder that is online.
// With no admin around that holder is the space's bot (internal/bot/keygrant.go
// answers the joiner's instance-key nudge), which is why auto links need a
// vetted bot that holds the key, and fall back to the manual queue without one.
//
// Two more fallbacks keep "open" from meaning "unwatched" or "unbilled":
//   - On a per-seat plan (LCHAT_PAID_SEATS from cloud), an auto link stops at
//     the paid head count and the knock waits in the queue like any request.
//     It never buys seats by itself.
//   - Every instant join is reported to the admins: a push, batched when
//     several people arrive together, and a line in the Admin app's links
//     section (recentLinkJoins) they can act on.

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"sync"
	"time"

	"lchat/internal/apns"
	"lchat/internal/httpjson"
)

// pushThrottle is one "at most once per window" clock for an admin push.
// In-memory on purpose: a restart at worst re-notifies once.
type pushThrottle struct {
	mu   sync.Mutex
	last time.Time
}

// take reports whether a push may go now, and if so starts the next window.
func (t *pushThrottle) take(every time.Duration) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if time.Since(t.last) < every {
		return false
	}
	t.last = time.Now()
	return true
}

// joinPushState is the Server's join-link push and approval bookkeeping.
type joinPushState struct {
	requests pushThrottle // "someone asked to join" (pushJoinNotice)

	// Instant joins are batched: the first arms a timer, and when it fires
	// one push covers everyone who arrived since.
	joinedMu    sync.Mutex
	joinedArmed bool
	joinedSince int64

	// autoMu serialises the seat check with the approval it allows, so two
	// knocks racing for the last seat can't both take it.
	autoMu sync.Mutex
}

// joinedBatch is how long the first instant join waits for company before
// the admins hear about it.
const joinedBatch = 2 * time.Minute

// autoJoinBlocked says why this space can't let people in from a link with
// no admin around ("" = it can). The only reason today: no always-online
// member to hand over the space key.
func (s *Server) autoJoinBlocked() string {
	if !s.db.hasKeyGrantingBot() {
		return "no_bot"
	}
	return ""
}

// seatUse returns the paid seat count (0 = no limit) and how many people,
// bots excluded, are members now: the same count cloud bills per seat on.
func (s *Server) seatUse() (paid, used int) {
	if s.paidSeats <= 0 {
		return 0, 0
	}
	return s.paidSeats, s.db.peopleCount()
}

func (s *Server) seatsFull() bool {
	paid, used := s.seatUse()
	return paid > 0 && used >= paid
}

// effectiveApproval is how a knock on l will be handled right now: 'auto'
// only while every condition for an instant join holds. seatsFull is true
// when an auto link is falling back because the paid seats are taken, so the
// join page can say why it's asking for a note.
func (s *Server) effectiveApproval(l JoinLink) (mode string, seatsFull bool) {
	if l.Approval != "auto" || s.autoJoinBlocked() != "" {
		return "manual", false
	}
	if s.seatsFull() {
		return "manual", true
	}
	return "auto", false
}

// autoApprove lets a fresh knock on an auto link straight in, or reports
// false (the request then waits in the queue like any other).
func (s *Server) autoApprove(l JoinLink, reqID string) (string, bool) {
	s.joinPush.autoMu.Lock()
	defer s.joinPush.autoMu.Unlock()
	if mode, _ := s.effectiveApproval(l); mode != "auto" {
		return "", false
	}
	uid, pub, err := s.db.approveJoinRequest(reqID, "auto")
	if err != nil {
		log.Printf("join links: auto-approve: %v", err)
		return "", false
	}
	s.afterJoinApproved(reqID, uid, pub, "auto")
	s.noteInstantJoin()
	return uid, true
}

// afterJoinApproved is everything past the approval's commit, shared by the
// admin's tap and an auto link. It mirrors a first-device invite claim plus
// setPubkey. Best-effort on purpose: the member exists and their token works,
// and their client re-registers the same key on boot if this write was lost.
func (s *Server) afterJoinApproved(reqID, uid, pub, actor string) {
	if err := s.db.setUserPublicKey(uid, pub, ""); err == nil {
		out, _ := json.Marshal(map[string]any{"type": "joined", "user_id": uid})
		s.hub.broadcast <- outbound{data: out}
	}
	_ = s.db.joinDefaultThreads(uid)
	act := "join.approved"
	if actor == "auto" {
		act = "join.auto"
	}
	s.db.addAudit(actor, act, uid, "", "", reqID)
	s.notifyAdmins(map[string]any{"type": "join_request_decided", "request_id": reqID})
}

// noteInstantJoin arms the batched "joined" push if it isn't armed already.
func (s *Server) noteInstantJoin() {
	j := &s.joinPush
	j.joinedMu.Lock()
	defer j.joinedMu.Unlock()
	if j.joinedArmed {
		return
	}
	j.joinedArmed = true
	j.joinedSince = time.Now().Unix()
	time.AfterFunc(joinedBatch, func() { s.flushJoinedPush() })
}

// flushJoinedPush sends the batched push: who arrived since the batch armed,
// by link. Names are sealed (the server never has them), so it says how many
// and through which link; the Admin app shows who.
func (s *Server) flushJoinedPush() int {
	j := &s.joinPush
	j.joinedMu.Lock()
	since := j.joinedSince
	j.joinedArmed = false
	j.joinedMu.Unlock()

	byLink, err := s.db.linkJoinsSince(since, true)
	if err != nil || len(byLink) == 0 {
		return 0
	}
	admins, err := s.db.adminUserIDs()
	if err != nil || len(admins) == 0 {
		return 0
	}
	recipients := make(map[string]bool, len(admins))
	for _, id := range admins {
		recipients[id] = true
	}
	title, body := joinedNoticeText(s.db.getGroupName(), byLink)
	payload, _ := json.Marshal(map[string]any{"joinreq": true, "title": title, "body": body})
	sent := s.sendToRecipients(payload, "joinreq", "", false, recipients)
	sent += s.apnsAnnounce(apns.Alert{Title: title, Body: body, Kind: apns.KindJoin}, recipients)
	log.Printf("join links: told admins about instant joins (%d subscription(s))", sent)
	return sent
}

// linkCount is how many people came in through one link in a batch.
type linkCount struct {
	Label string
	N     int
}

// joinedNoticeText words the batched push. The link label is admin-set text
// (branding class), so it's fine in a notification.
func joinedNoticeText(space string, byLink []linkCount) (title, body string) {
	total := 0
	for _, c := range byLink {
		total += c.N
	}
	title = space
	switch {
	case total == 1:
		body = fmt.Sprintf("Someone new joined from the %s link.", byLink[0].Label)
	case len(byLink) == 1:
		body = fmt.Sprintf("%s people joined from the %s link.", groupThousands(total), byLink[0].Label)
	default:
		body = fmt.Sprintf("%s people joined from your join links.", groupThousands(total))
	}
	return title, body + " Open the Admin app to say welcome."
}

// ---- queries ---------------------------------------------------------------

// hasKeyGrantingBot reports whether the space has a vetted bot (one that
// reads the whole roster) that has a device and holds the space key: the
// member that answers a new joiner's key nudge when no admin is online.
func (db *DB) hasKeyGrantingBot() bool {
	var n int
	db.sql.QueryRow(`
		SELECT COUNT(*) FROM users u
		JOIN bot_configs b ON b.user_id = u.id
		JOIN instance_keys k ON k.user_id = u.id
		WHERE COALESCE(u.is_agent, 0) = 1 AND COALESCE(b.available_to_members, 0) = 1
		  AND EXISTS (SELECT 1 FROM device_tokens d WHERE d.user_id = u.id)`).Scan(&n)
	return n > 0
}

// peopleCount is the member head count, bots excluded: what a per-seat plan
// pays for (the same count controlapi.ReadStatus reports to cloud).
func (db *DB) peopleCount() int {
	var n int
	db.sql.QueryRow("SELECT COUNT(*) FROM users WHERE COALESCE(is_agent, 0) = 0").Scan(&n)
	return n
}

// linkJoinsSince counts members who came in through a join link since a unix
// time, per link label. instantOnly limits it to auto approvals.
func (db *DB) linkJoinsSince(since int64, instantOnly bool) ([]linkCount, error) {
	q := `SELECT COALESCE(l.label, ''), COUNT(*) FROM join_requests r
		LEFT JOIN join_links l ON l.id = r.link_id
		WHERE r.status = 'approved' AND r.decided_at >= ?`
	if instantOnly {
		q += " AND r.decided_by = 'auto'"
	}
	rows, err := db.sql.Query(q+" GROUP BY l.label ORDER BY COUNT(*) DESC, l.label", since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []linkCount{}
	for rows.Next() {
		var c linkCount
		if err := rows.Scan(&c.Label, &c.N); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// LinkJoin is one recent arrival through a join link, for the Admin app's
// stream: the client resolves the name from the roster (it's sealed).
type LinkJoin struct {
	UserID    string `json:"user_id"`
	LinkID    string `json:"link_id"`
	LinkLabel string `json:"link_label"`
	JoinedAt  int64  `json:"joined_at"`
	Instant   bool   `json:"instant"`
}

// recentLinkJoins lists the last week's arrivals through join links who are
// still members, newest first.
func (db *DB) recentLinkJoins(since int64) ([]LinkJoin, error) {
	rows, err := db.sql.Query(`
		SELECT r.user_id, r.link_id, COALESCE(l.label, ''), r.decided_at, r.decided_by = 'auto'
		FROM join_requests r
		LEFT JOIN join_links l ON l.id = r.link_id
		JOIN users u ON u.id = r.user_id
		WHERE r.status = 'approved' AND r.decided_at >= ?
		ORDER BY r.decided_at DESC LIMIT 50`, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []LinkJoin{}
	for rows.Next() {
		var j LinkJoin
		if err := rows.Scan(&j.UserID, &j.LinkID, &j.LinkLabel, &j.JoinedAt, &j.Instant); err != nil {
			return nil, err
		}
		out = append(out, j)
	}
	return out, rows.Err()
}

// autoAllowed refuses to switch a link to 'auto' in a space that can't honour
// it yet (409 with the reason, which the Admin app words). Switching back to
// manual is always allowed.
func (s *Server) autoAllowed(w http.ResponseWriter, approval string) bool {
	if approval != "auto" {
		return true
	}
	if why := s.autoJoinBlocked(); why != "" {
		httpjson.Error(w, http.StatusConflict, why)
		return false
	}
	return true
}
