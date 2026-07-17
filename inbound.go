package main

// 🤖 The inbound pipeline — Jelly's ActionMailbox equivalent, fed by Postmark's
// inbound webhook (each team's Postmark server stream posts to that team's own
// subdomain, so arrival at this process IS the team routing). This is the one
// moment the server sees plaintext mail: it threads, creates contacts, and
// runs the rules engine on the transient plaintext, seals everything to the
// team public key, stores only the blobs, and lets the plaintext go. See
// docs/jelly-on-eleven.md § The webhook compromise.
//
// Threading matches Jelly's IncomingEmailProcessing exactly: dedupe by RFC
// Message-ID, then In-Reply-To → References (newest match wins). There is no
// subject-based fallback — subjects only *title* new conversations.

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
)

type emailAddr struct {
	Email string `json:"email"`
	Name  string `json:"name,omitempty"`
}

type inAttachment struct {
	Name    string
	Mime    string
	Content []byte
}

// inboundEmail is the parsed form every ingest source (webhook, demo importer,
// tests) reduces to before hitting the shared pipeline.
type inboundEmail struct {
	MessageID   string // bare, no <>
	InReplyTo   string
	References  []string
	From        emailAddr
	To          []emailAddr
	Cc          []emailAddr
	Subject     string
	Text        string
	HTML        string
	Date        time.Time
	Attachments []inAttachment

	AutoSubmitted bool     // Auto-Submitted / Precedence / X-Jelly-Autoresponse — never autorespond back
	Forwarded     bool     // X-Jelly-Forwarded — a forward rule's own output; never re-forward
	SpamScore     *float64 // parsed from X-Spam-Status/X-Spam-Score when the upstream filter set one
}

// sealedMessage is the shape inside every messages.sealed blob — the contract
// the web client decrypts against (web/static/app.js renderMessage).
type sealedMessage struct {
	Subject     string          `json:"subject"`
	From        emailAddr       `json:"from"`
	To          []emailAddr     `json:"to,omitempty"`
	Cc          []emailAddr     `json:"cc,omitempty"`
	Text        string          `json:"text,omitempty"`
	HTML        string          `json:"html,omitempty"`
	Attachments []attachmentRef `json:"attachments,omitempty"`
}

type attachmentRef struct {
	ID   int64  `json:"id"`
	Name string `json:"name"`
	Mime string `json:"mime"`
	Size int    `json:"size"`
}

var reFwdPrefix = regexp.MustCompile(`(?i)^\s*((re|fwd?|aw)\s*:\s*)+`)
var reSpamScore = regexp.MustCompile(`score=(-?[0-9.]+)`)

// cleanSubject collapses stacked reply/forward prefixes the way Jelly's
// remove_redundant_prefix_modifiers does: "RE: Re: Fwd: Hi" → "Re: Hi".
func cleanSubject(s string) string {
	s = strings.TrimSpace(s)
	loc := reFwdPrefix.FindString(s)
	if loc == "" {
		return s
	}
	rest := strings.TrimSpace(s[len(loc):])
	if strings.HasPrefix(strings.ToLower(loc), "f") {
		return "Fwd: " + rest
	}
	return "Re: " + rest
}

func normalizeMessageID(id string) string {
	return strings.Trim(strings.TrimSpace(id), "<>")
}

func formatAddr(a emailAddr) string {
	if a.Name != "" {
		return fmt.Sprintf("%s <%s>", a.Name, a.Email)
	}
	return a.Email
}

func formatAddrs(as []emailAddr) string {
	parts := make([]string, 0, len(as))
	for _, a := range as {
		parts = append(parts, formatAddr(a))
	}
	return strings.Join(parts, ", ")
}

// textPreview reduces a message to the short line conversation lists show.
// Computed at ingest (while plaintext exists) and stored sealed.
var reTags = regexp.MustCompile(`<[^>]*>`)
var reSpace = regexp.MustCompile(`\s+`)

func textPreview(text, html string) string {
	t := text
	if t == "" {
		t = reTags.ReplaceAllString(html, " ")
	}
	t = strings.NewReplacer("&nbsp;", " ", "&amp;", "&", "&lt;", "<", "&gt;", ">", "&#39;", "'", "&quot;", `"`).Replace(t)
	t = strings.TrimSpace(reSpace.ReplaceAllString(t, " "))
	if len(t) > 140 {
		cut := t[:140]
		if i := strings.LastIndex(cut, " "); i > 100 {
			cut = cut[:i]
		}
		t = cut + "…"
	}
	return t
}

// ingestInbound is the whole inbound pipeline. Returns the conversation id,
// message row id, and whether a new conversation was created. A duplicate
// Message-ID is a silent no-op (msgID 0), matching Jelly's idempotency.
func (s *Server) ingestInbound(e *inboundEmail) (convID, msgID int64, isNew bool, err error) {
	e.MessageID = normalizeMessageID(e.MessageID)
	e.InReplyTo = normalizeMessageID(e.InReplyTo)

	if e.MessageID != "" {
		var n int
		s.db.QueryRow(`SELECT COUNT(*) FROM messages WHERE message_id=?`, e.MessageID).Scan(&n)
		if n > 0 {
			return 0, 0, false, nil
		}
	}

	contactID, err := s.findOrCreateContact(e.From.Email, e.From.Name)
	if err != nil {
		return 0, 0, false, fmt.Errorf("contact: %w", err)
	}

	at := e.Date.UnixMilli()
	if e.Date.IsZero() {
		at = now()
	}

	// Spam short-circuits threading, exactly as Jelly's meets_spam_criteria?
	// does: a blocked sender or an over-threshold filter score forces a fresh
	// conversation created straight into the spam view.
	spam := s.contactBlocked(contactID) || (e.SpamScore != nil && *e.SpamScore >= s.spamThreshold())

	// Threading: In-Reply-To first, then the newest stored message whose
	// Message-ID appears in References. Spam never threads.
	var prevRowID int64
	var status string
	if !spam {
		if e.InReplyTo != "" {
			s.db.QueryRow(`SELECT id, conversation_id FROM messages WHERE message_id=? ORDER BY created_at DESC LIMIT 1`,
				e.InReplyTo).Scan(&prevRowID, &convID)
		}
		if convID == 0 && len(e.References) > 0 {
			refs := make([]string, 0, len(e.References))
			args := make([]any, 0, len(e.References))
			for _, r := range e.References {
				if r = normalizeMessageID(r); r != "" {
					refs = append(refs, "?")
					args = append(args, r)
				}
			}
			if len(refs) > 0 {
				s.db.QueryRow(`SELECT id, conversation_id FROM messages WHERE message_id IN (`+strings.Join(refs, ",")+
					`) ORDER BY created_at DESC LIMIT 1`, args...).Scan(&prevRowID, &convID)
			}
		}
		if convID != 0 {
			s.db.QueryRow(`SELECT status FROM conversations WHERE id=?`, convID).Scan(&status)
			if status == "trash" || status == "spam" {
				// A reply into a discarded conversation starts fresh (Jelly's
				// discarded? check) rather than resurrecting the trash.
				convID, prevRowID = 0, 0
			}
		}
	}

	if convID == 0 {
		isNew = true
		newStatus := "open"
		if spam {
			newStatus = "spam"
		}
		subjectSealed, serr := sealJSON(s.teamPub(), map[string]string{"subject": cleanSubject(e.Subject)})
		if serr != nil {
			return 0, 0, false, serr
		}
		res, ierr := s.db.Exec(`INSERT INTO conversations(subject_sealed,status,created_at) VALUES(?, ?, ?)`,
			subjectSealed, newStatus, at)
		if ierr != nil {
			return 0, 0, false, ierr
		}
		convID, _ = res.LastInsertId()
		if mb := s.defaultMailboxID(); mb != 0 {
			s.db.Exec(`INSERT OR IGNORE INTO conversation_mailboxes(conversation_id,mailbox_id) VALUES(?,?)`, convID, mb)
		}
	} else if status == "archived" {
		// New inbound mail reopens an archived conversation (Jelly's
		// `conversation.open! unless conversation.spam?`).
		s.db.Exec(`UPDATE conversations SET status='open', status_changed_at=? WHERE id=?`, at, convID)
		s.logActivity(convID, "reopened", 0, 0, `{"cause":"new_message"}`, at)
	}

	sealed := sealedMessage{Subject: e.Subject, From: e.From, To: e.To, Cc: e.Cc, Text: e.Text, HTML: e.HTML}
	for _, a := range e.Attachments {
		sealedBytes, aerr := sealBytes(s.teamPub(), a.Content)
		if aerr != nil {
			return 0, 0, false, aerr
		}
		res, aerr := s.db.Exec(`INSERT INTO attachments(sealed_bytes,created_at) VALUES(?,?)`, sealedBytes, at)
		if aerr != nil {
			return 0, 0, false, aerr
		}
		aid, _ := res.LastInsertId()
		sealed.Attachments = append(sealed.Attachments, attachmentRef{ID: aid, Name: a.Name, Mime: a.Mime, Size: len(a.Content)})
	}
	sealedBlob, err := sealJSON(s.teamPub(), sealed)
	if err != nil {
		return 0, 0, false, err
	}

	var prevPtr any
	if prevRowID > 0 {
		prevPtr = prevRowID
	}
	res, err := s.db.Exec(`INSERT INTO messages(conversation_id,inbound,message_id,previous_message_id,contact_id,sealed,sent_at,created_at)
		VALUES(?,1,?,?,?,?,?,?)`, convID, e.MessageID, prevPtr, contactID, sealedBlob, at, at)
	if err != nil {
		return 0, 0, false, err
	}
	msgID, _ = res.LastInsertId()
	// Attachments created above get tied to their message now that it exists.
	for _, ref := range sealed.Attachments {
		s.db.Exec(`UPDATE attachments SET message_id=? WHERE id=?`, msgID, ref.ID)
	}

	previewSealed, _ := sealJSON(s.teamPub(), map[string]string{"text": textPreview(e.Text, e.HTML)})
	s.db.Exec(`UPDATE conversations SET last_message_at=?, last_message_inbound=1, preview_sealed=?,
		messages_count=messages_count+1 WHERE id=?`, at, previewSealed, convID)
	s.db.Exec(`UPDATE contacts SET last_message_at=? WHERE id=?`, at, contactID)

	// Contacts for the other people on the thread (never the team's own
	// addresses, never the sender twice).
	for _, a := range append(append([]emailAddr{}, e.To...), e.Cc...) {
		if a.Email == "" || strings.EqualFold(a.Email, e.From.Email) || s.isTeamAddress(a.Email) {
			continue
		}
		s.findOrCreateContact(a.Email, a.Name)
	}

	kind := "received_reply"
	if isNew {
		kind = "received_new_message"
	}
	s.logActivity(convID, kind, 0, 0, "", at)

	s.applyRules(convID, msgID, contactID, e, at)
	if isNew && !spam && !e.AutoSubmitted {
		s.maybeAutorespond(convID, msgID, contactID, e, at)
	}
	s.bumpConv(convID)
	return convID, msgID, isNew, nil
}

func (s *Server) contactBlocked(contactID int64) bool {
	var blocked int
	s.db.QueryRow(`SELECT blocked FROM contacts WHERE id=?`, contactID).Scan(&blocked)
	return blocked == 1
}

// spamThreshold: filter scores at or above this mark a fresh conversation as
// spam (Jelly's default_spam_score_threshold). Team-tunable in settings.
func (s *Server) spamThreshold() float64 {
	if v, err := strconv.ParseFloat(s.getConfig("spam_threshold"), 64); err == nil && v > 0 {
		return v
	}
	return 5.0
}

// ---- Postmark inbound webhook ----------------------------------------------

// postmarkInbound is the subset of Postmark's inbound JSON we consume.
// https://postmarkapp.com/developer/webhooks/inbound-webhook
type postmarkInbound struct {
	FromFull  postmarkAddr   `json:"FromFull"`
	ToFull    []postmarkAddr `json:"ToFull"`
	CcFull    []postmarkAddr `json:"CcFull"`
	Subject   string         `json:"Subject"`
	MessageID string         `json:"MessageID"` // Postmark's UUID, not the RFC id
	Date      string         `json:"Date"`
	TextBody  string         `json:"TextBody"`
	HtmlBody  string         `json:"HtmlBody"`
	Headers   []struct {
		Name  string `json:"Name"`
		Value string `json:"Value"`
	} `json:"Headers"`
	Attachments []struct {
		Name        string `json:"Name"`
		Content     string `json:"Content"`
		ContentType string `json:"ContentType"`
	} `json:"Attachments"`
}

type postmarkAddr struct {
	Email string `json:"Email"`
	Name  string `json:"Name"`
}

func (p *postmarkInbound) header(name string) string {
	for _, h := range p.Headers {
		if strings.EqualFold(h.Name, name) {
			return h.Value
		}
	}
	return ""
}

func (p *postmarkInbound) toInboundEmail() *inboundEmail {
	e := &inboundEmail{
		Subject: p.Subject,
		Text:    p.TextBody,
		HTML:    p.HtmlBody,
		From:    emailAddr{Email: p.FromFull.Email, Name: p.FromFull.Name},
	}
	for _, a := range p.ToFull {
		e.To = append(e.To, emailAddr{Email: a.Email, Name: a.Name})
	}
	for _, a := range p.CcFull {
		e.Cc = append(e.Cc, emailAddr{Email: a.Email, Name: a.Name})
	}
	// The RFC Message-ID lives in the headers; Postmark's own MessageID is a
	// stable fallback so idempotency still holds for senders that omit one.
	if mid := p.header("Message-ID"); mid != "" {
		e.MessageID = mid
	} else if p.MessageID != "" {
		e.MessageID = p.MessageID + "@postmark"
	}
	e.InReplyTo = p.header("In-Reply-To")
	if refs := p.header("References"); refs != "" {
		e.References = strings.Fields(refs)
	}
	if t, err := time.Parse(time.RFC1123Z, p.Date); err == nil {
		e.Date = t
	} else if t, err := time.Parse("Mon, 2 Jan 2006 15:04:05 -0700", p.Date); err == nil {
		e.Date = t
	} else {
		e.Date = time.Now()
	}
	// Loop-breakers and machine-mail markers (Jelly's SendAutoresponderJob
	// suppression set): anything auto-submitted never gets an autoresponse.
	if v := strings.ToLower(p.header("Auto-Submitted")); v != "" && v != "no" {
		e.AutoSubmitted = true
	}
	switch strings.ToLower(p.header("Precedence")) {
	case "auto_reply", "bulk", "list", "junk":
		e.AutoSubmitted = true
	}
	if p.header("X-Jelly-Autoresponse") != "" || p.header("X-Autoreply") != "" {
		e.AutoSubmitted = true
	}
	if p.header("X-Jelly-Forwarded") != "" {
		e.Forwarded = true
	}
	// Upstream spam filter verdicts: "X-Spam-Status: Yes, score=7.2 ..." or a
	// bare "X-Spam-Score: 7.2".
	if v := p.header("X-Spam-Status"); v != "" {
		if m := reSpamScore.FindStringSubmatch(v); m != nil {
			if f, err := strconv.ParseFloat(m[1], 64); err == nil {
				e.SpamScore = &f
			}
		}
	} else if v := p.header("X-Spam-Score"); v != "" {
		if f, err := strconv.ParseFloat(strings.TrimSpace(v), 64); err == nil {
			e.SpamScore = &f
		}
	}
	for _, a := range p.Attachments {
		content, err := base64.StdEncoding.DecodeString(a.Content)
		if err != nil {
			continue
		}
		e.Attachments = append(e.Attachments, inAttachment{Name: a.Name, Mime: a.ContentType, Content: content})
	}
	return e
}

// handleInboundWebhook receives Postmark's POST. Gated by the per-team webhook
// token (hash-stored, like every credential) carried in the URL Postmark is
// configured with: https://<team>.letsjelly.com/api/inbound/postmark?token=…
func (s *Server) handleInboundWebhook(w http.ResponseWriter, r *http.Request) {
	tok := r.URL.Query().Get("token")
	if tok == "" || hashToken(tok) != s.getConfig("inbound_token_hash") {
		http.Error(w, "bad token", http.StatusUnauthorized)
		return
	}
	var p postmarkInbound
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 35<<20)).Decode(&p); err != nil {
		http.Error(w, "bad payload", http.StatusBadRequest)
		return
	}
	if p.header("X-Jelly-Ignore") != "" {
		w.WriteHeader(http.StatusOK) // explicit loop-breaker header, dropped silently
		return
	}
	if _, _, _, err := s.ingestInbound(p.toInboundEmail()); err != nil {
		http.Error(w, "ingest failed", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusOK)
}
