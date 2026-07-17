package main

// 🤖 The autoresponder — Jelly's SendAutoresponderJob, folded into ingest.
// Like rule definitions, the autoresponse template is stored readable by the
// server: it has to compose and relay the reply unattended when mail arrives,
// so sealing the template would be theatre (the plaintext-at-rest table in
// docs/jelly-on-eleven.md carries the row). What gets *stored* about each
// sent autoresponse is sealed like any other outbound message.
//
// Suppression set, per Jelly: never to auto-submitted mail (the caller
// checks), never to spam or blocked senders, only on brand-new conversations,
// and at most once per contact per 24h so a back-and-forth doesn't ping-pong.

import (
	"encoding/json"
	"fmt"
)

const autoresponseCooldown = int64(24 * 60 * 60 * 1000)

func (s *Server) maybeAutorespond(convID, inboundMsgID, contactID int64, e *inboundEmail, at int64) {
	if s.getConfig("autoresponder_enabled") != "1" || s.postmarkToken == "" {
		return
	}
	body := s.getConfig("autoresponder_body")
	if body == "" {
		return
	}
	var last int64
	s.db.QueryRow(`SELECT COALESCE(last_autoresponse_at,0) FROM contacts WHERE id=?`, contactID).Scan(&last)
	if at-last < autoresponseCooldown {
		return
	}
	var fromEmail, fromName string
	var fromID int64
	s.db.QueryRow(`SELECT id,email,name FROM account_addresses ORDER BY id LIMIT 1`).Scan(&fromID, &fromEmail, &fromName)
	if fromEmail == "" {
		return
	}
	subject := s.getConfig("autoresponder_subject")
	if subject == "" {
		subject = "Re: " + cleanSubject(e.Subject)
	}
	html := "<p>" + body + "</p>"

	p := &postmarkOutbound{
		From:     fmt.Sprintf("%s <%s>", firstNonEmpty(fromName, s.teamName()), fromEmail),
		To:       formatAddr(e.From),
		Subject:  subject,
		HtmlBody: html,
		TextBody: body,
	}
	// Jelly's exact machine-mail header set, so the far side (including
	// another Jelly) never autoresponds back.
	addHeader(p, "Auto-Submitted", "auto-replied")
	addHeader(p, "Precedence", "auto_reply")
	addHeader(p, "X-Auto-Response-Suppress", "All")
	addHeader(p, "X-Jelly-Autoresponse", "true")
	if e.MessageID != "" {
		addHeader(p, "In-Reply-To", "<"+e.MessageID+">")
	}
	if err := s.relayPostmark(p); err != nil {
		return // best-effort: the inbound message itself already landed
	}

	messageID := randomToken() + "@" + firstNonEmpty(s.baseHost, "jelly.local")
	sealed, err := sealJSON(s.teamPub(), sealedMessage{
		Subject: subject,
		From:    emailAddr{Email: fromEmail, Name: firstNonEmpty(fromName, s.teamName())},
		To:      []emailAddr{e.From},
		Text:    body,
		HTML:    html,
	})
	if err != nil {
		return
	}
	msgID, err := s.storeOutbound(convID, 0, messageID, inboundMsgID, sealed, textPreview(body, ""), at+1)
	if err != nil {
		return
	}
	s.db.Exec(`UPDATE messages SET autoresponse=1 WHERE id=?`, msgID)
	s.db.Exec(`UPDATE contacts SET last_autoresponse_at=? WHERE id=?`, at, contactID)
	meta, _ := json.Marshal(map[string]int64{"account_address_id": fromID})
	s.logActivity(convID, "autoresponse_sent", 0, 0, string(meta), at+1)
}
