package main

// 🤖 Outbound replies. The unavoidable transit compromise lives here, stated
// plainly: to relay real email the server must hand Postmark plaintext, so a
// reply's content is visible to this process for the duration of the send.
// What's *stored* is only the sealed copy the composing browser produced —
// the server seals nothing on this path and forgets the plaintext when the
// request ends. Threading headers follow Jelly's MessageMailer: In-Reply-To =
// the previous message, References = the whole prior chain, oldest first.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"
)

// referencesChain walks previous_message_id links up from a message row,
// returning Message-IDs oldest-first (Jelly's all_previous_messages CTE).
func (s *Server) referencesChain(msgRowID int64) []string {
	var out []string
	for i := 0; msgRowID != 0 && i < 100; i++ {
		var mid string
		var prev *int64
		if err := s.db.QueryRow(`SELECT message_id, previous_message_id FROM messages WHERE id=?`, msgRowID).
			Scan(&mid, &prev); err != nil {
			break
		}
		if mid != "" {
			out = append([]string{mid}, out...)
		}
		if prev == nil {
			break
		}
		msgRowID = *prev
	}
	return out
}

type postmarkOutbound struct {
	From     string `json:"From"`
	To       string `json:"To"`
	Cc       string `json:"Cc,omitempty"`
	Subject  string `json:"Subject"`
	HtmlBody string `json:"HtmlBody,omitempty"`
	TextBody string `json:"TextBody,omitempty"`
	Headers  []struct {
		Name  string `json:"Name"`
		Value string `json:"Value"`
	} `json:"Headers,omitempty"`
	MessageStream string `json:"MessageStream,omitempty"`
}

var postmarkAPI = "https://api.postmarkapp.com/email" // swapped out by tests

func (s *Server) relayPostmark(p *postmarkOutbound) error {
	body, _ := json.Marshal(p)
	req, err := http.NewRequest("POST", postmarkAPI, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("X-Postmark-Server-Token", s.postmarkToken)
	client := &http.Client{Timeout: 15 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("postmark: HTTP %d", resp.StatusCode)
	}
	return nil
}

func (s *Server) handleReply(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		FromAddressID int64       `json:"from_address_id"`
		To            []emailAddr `json:"to"`
		Cc            []emailAddr `json:"cc"`
		Subject       string      `json:"subject"`
		Text          string      `json:"text"`
		HTML          string      `json:"html"`
		Sealed        string      `json:"sealed"`  // client-sealed copy for storage
		Archive       bool        `json:"archive"` // send-and-archive
	}
	if !readJSON(w, r, &req) {
		return
	}
	convID := pathID(r)
	if !s.conversationExists(convID) {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if len(req.To) == 0 || req.To[0].Email == "" {
		http.Error(w, "recipient required", http.StatusBadRequest)
		return
	}
	if req.Sealed == "" {
		http.Error(w, "missing sealed copy", http.StatusBadRequest)
		return
	}
	var fromEmail, fromName string
	if err := s.db.QueryRow(`SELECT email,name FROM account_addresses WHERE id=?`, req.FromAddressID).
		Scan(&fromEmail, &fromName); err != nil {
		http.Error(w, "unknown from address", http.StatusBadRequest)
		return
	}

	at := now()
	messageID := randomToken() + "@" + firstNonEmpty(s.baseHost, "jelly.local")
	var prevRowID int64
	var prevMessageID string
	s.db.QueryRow(`SELECT id, message_id FROM messages WHERE conversation_id=? ORDER BY sent_at DESC, id DESC LIMIT 1`,
		convID).Scan(&prevRowID, &prevMessageID)

	// Relay first: a failed send stores nothing (no drafts in this prototype;
	// the composer keeps the text).
	if s.postmarkToken != "" {
		p := &postmarkOutbound{
			From:     fmt.Sprintf("%s (%s) <%s>", m.Name, firstNonEmpty(fromName, s.teamName()), fromEmail),
			To:       formatAddrs(req.To),
			Cc:       formatAddrs(req.Cc),
			Subject:  req.Subject,
			HtmlBody: req.HTML,
			TextBody: req.Text,
		}
		if prevMessageID != "" {
			addHeader(p, "In-Reply-To", "<"+prevMessageID+">")
			refs := s.referencesChain(prevRowID)
			for i, ref := range refs {
				refs[i] = "<" + ref + ">"
			}
			addHeader(p, "References", strings.Join(refs, " "))
		}
		if err := s.relayPostmark(p); err != nil {
			http.Error(w, "relay failed: "+err.Error(), http.StatusBadGateway)
			return
		}
	}

	msgID, err := s.storeOutbound(convID, m.ID, messageID, prevRowID, req.Sealed, textPreview(req.Text, req.HTML), at)
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	// Outbound recipients become contacts too (Jelly's
	// CreateContactsForOutboundRecipientsJob).
	for _, a := range append(append([]emailAddr{}, req.To...), req.Cc...) {
		if a.Email != "" && !s.isTeamAddress(a.Email) {
			s.findOrCreateContact(a.Email, a.Name)
		}
	}
	kind := "reply_sent"
	if prevRowID == 0 {
		kind = "message_sent"
	}
	s.logActivity(convID, kind, m.ID, 0, "", at)
	if req.Archive {
		s.db.Exec(`UPDATE conversations SET status='archived', status_changed_at=? WHERE id=? AND status='open'`, at, convID)
		s.logActivity(convID, "archived", m.ID, 0, `{"cause":"send_and_archive"}`, at)
	}
	// Sending marks it read for the sender and consumes their draft.
	s.db.Exec(`INSERT INTO reads(conversation_id,member_id,last_seen_at) VALUES(?,?,?)
		ON CONFLICT(conversation_id,member_id) DO UPDATE SET last_seen_at=excluded.last_seen_at`, convID, m.ID, at+1)
	s.db.Exec(`DELETE FROM drafts WHERE conversation_id=? AND member_id=?`, convID, m.ID)
	s.bumpConv(convID)
	writeJSON(w, map[string]any{"id": msgID, "relayed": s.postmarkToken != ""})
}

// handleCompose starts a brand-new outbound conversation (Jelly's "new
// conversation" composer): relay first, then create the conversation and its
// first message. Same storage posture as replies — the server stores only the
// client-sealed copy, sealing just the subject/preview it already transiently
// holds for the relay.
func (s *Server) handleCompose(w http.ResponseWriter, r *http.Request, m *Member) {
	var req struct {
		FromAddressID int64       `json:"from_address_id"`
		To            []emailAddr `json:"to"`
		Cc            []emailAddr `json:"cc"`
		Subject       string      `json:"subject"`
		Text          string      `json:"text"`
		HTML          string      `json:"html"`
		Sealed        string      `json:"sealed"`
		Archive       bool        `json:"archive"`
	}
	if !readJSON(w, r, &req) {
		return
	}
	if len(req.To) == 0 || req.To[0].Email == "" {
		http.Error(w, "recipient required", http.StatusBadRequest)
		return
	}
	if req.Sealed == "" {
		http.Error(w, "missing sealed copy", http.StatusBadRequest)
		return
	}
	if strings.TrimSpace(req.Subject) == "" {
		http.Error(w, "subject required", http.StatusBadRequest)
		return
	}
	var fromEmail, fromName string
	if err := s.db.QueryRow(`SELECT email,name FROM account_addresses WHERE id=?`, req.FromAddressID).
		Scan(&fromEmail, &fromName); err != nil {
		http.Error(w, "unknown from address", http.StatusBadRequest)
		return
	}

	at := now()
	messageID := randomToken() + "@" + firstNonEmpty(s.baseHost, "jelly.local")
	if s.postmarkToken != "" {
		p := &postmarkOutbound{
			From:     fmt.Sprintf("%s (%s) <%s>", m.Name, firstNonEmpty(fromName, s.teamName()), fromEmail),
			To:       formatAddrs(req.To),
			Cc:       formatAddrs(req.Cc),
			Subject:  req.Subject,
			HtmlBody: req.HTML,
			TextBody: req.Text,
		}
		if err := s.relayPostmark(p); err != nil {
			http.Error(w, "relay failed: "+err.Error(), http.StatusBadGateway)
			return
		}
	}

	subjectSealed, err := sealJSON(s.teamPub(), map[string]string{"subject": cleanSubject(req.Subject)})
	if err != nil {
		http.Error(w, "seal failed", http.StatusInternalServerError)
		return
	}
	status := "open"
	if req.Archive {
		status = "archived"
	}
	res, err := s.db.Exec(`INSERT INTO conversations(subject_sealed,status,created_at) VALUES(?,?,?)`,
		subjectSealed, status, at)
	if err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	convID, _ := res.LastInsertId()
	if mb := s.defaultMailboxID(); mb != 0 {
		s.db.Exec(`INSERT OR IGNORE INTO conversation_mailboxes(conversation_id,mailbox_id) VALUES(?,?)`, convID, mb)
	}
	if _, err := s.storeOutbound(convID, m.ID, messageID, 0, req.Sealed, textPreview(req.Text, req.HTML), at); err != nil {
		http.Error(w, "store failed", http.StatusInternalServerError)
		return
	}
	for _, a := range append(append([]emailAddr{}, req.To...), req.Cc...) {
		if a.Email != "" && !s.isTeamAddress(a.Email) {
			s.findOrCreateContact(a.Email, a.Name)
		}
	}
	s.logActivity(convID, "message_sent", m.ID, 0, "", at)
	s.db.Exec(`INSERT INTO reads(conversation_id,member_id,last_seen_at) VALUES(?,?,?)`, convID, m.ID, at+1)
	s.bumpConv(convID)
	writeJSON(w, map[string]any{"id": convID, "relayed": s.postmarkToken != ""})
}

// storeOutbound writes an outbound message row + conversation bookkeeping.
// Shared by the reply handler and the demo importer (which stores outgoing
// demo mail without relaying, like Jelly's perform_deliveries=false).
func (s *Server) storeOutbound(convID, memberID int64, messageID string, prevRowID int64, sealedBlob, preview string, at int64) (int64, error) {
	var prevPtr, memberPtr any
	if prevRowID > 0 {
		prevPtr = prevRowID
	}
	if memberID > 0 { // 0 = no member author (the autoresponder)
		memberPtr = memberID
	}
	res, err := s.db.Exec(`INSERT INTO messages(conversation_id,inbound,message_id,previous_message_id,member_id,sealed,sent_at,created_at)
		VALUES(?,0,?,?,?,?,?,?)`, convID, messageID, prevPtr, memberPtr, sealedBlob, at, at)
	if err != nil {
		return 0, err
	}
	msgID, _ := res.LastInsertId()
	previewSealed, _ := sealJSON(s.teamPub(), map[string]string{"text": preview})
	s.db.Exec(`UPDATE conversations SET last_message_at=?, last_message_inbound=0, preview_sealed=?,
		messages_count=messages_count+1 WHERE id=?`, at, previewSealed, convID)
	return msgID, nil
}

func addHeader(p *postmarkOutbound, name, value string) {
	p.Headers = append(p.Headers, struct {
		Name  string `json:"Name"`
		Value string `json:"Value"`
	}{name, value})
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}
