package main

// 🤖 The rules engine — Jelly's MailRule/MailRuleCondition, evaluated at ingest
// only. Rule definitions are deliberately plaintext in the DB: the server has
// to apply them while the transient inbound plaintext exists, so hiding them
// would be theatre (docs/jelly-on-eleven.md § What the server can see). Content
// conditions (subject/body) therefore work only at ingest — there is no
// retroactive re-run over the sealed archive, because the server can't read it.
// That's the honest cost of sealing, noted rather than papered over.

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
)

type ruleCondition struct {
	ID            int64  `json:"id"`
	CriteriaType  string `json:"criteria_type"`
	CriteriaValue string `json:"criteria_value"`
	MatchMode     string `json:"match_mode"`
}

type rule struct {
	ID                int64           `json:"id"`
	Description       string          `json:"description"`
	ConditionOperator string          `json:"condition_operator"`
	Active            bool            `json:"active"`
	AddLabelID        int64           `json:"action_add_label_id,omitempty"`
	MailboxID         int64           `json:"action_mailbox_id,omitempty"`
	ReplaceDefault    bool            `json:"replace_default_mailbox,omitempty"`
	AssignMemberID    int64           `json:"action_assign_member_id,omitempty"`
	Archive           bool            `json:"action_archive,omitempty"`
	MarkSpam          bool            `json:"action_mark_spam,omitempty"`
	BlockContact      bool            `json:"block_contact,omitempty"`
	ForwardTo         string          `json:"forward_to,omitempty"`
	Conditions        []ruleCondition `json:"conditions"`
}

func (s *Server) loadRules(activeOnly bool) []rule {
	q := `SELECT id,description,condition_operator,active,
		COALESCE(action_add_label_id,0),COALESCE(action_mailbox_id,0),replace_default_mailbox,
		COALESCE(action_assign_member_id,0),action_archive,action_mark_spam,block_contact,forward_to FROM rules`
	if activeOnly {
		q += ` WHERE active=1`
	}
	rows, err := s.db.Query(q + ` ORDER BY id`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []rule
	for rows.Next() {
		var r rule
		var active, replace, archive, spam, block int
		rows.Scan(&r.ID, &r.Description, &r.ConditionOperator, &active, &r.AddLabelID, &r.MailboxID,
			&replace, &r.AssignMemberID, &archive, &spam, &block, &r.ForwardTo)
		r.Active, r.ReplaceDefault, r.Archive, r.MarkSpam, r.BlockContact = active == 1, replace == 1, archive == 1, spam == 1, block == 1
		out = append(out, r)
	}
	for i := range out {
		crows, err := s.db.Query(`SELECT id,criteria_type,criteria_value,match_mode FROM rule_conditions WHERE rule_id=? ORDER BY id`, out[i].ID)
		if err != nil {
			continue
		}
		for crows.Next() {
			var c ruleCondition
			crows.Scan(&c.ID, &c.CriteriaType, &c.CriteriaValue, &c.MatchMode)
			out[i].Conditions = append(out[i].Conditions, c)
		}
		crows.Close()
	}
	return out
}

// matchText is Jelly's MailRuleCondition#match_text: case-insensitive
// substring, or a case-insensitive regex. Go's RE2 can't backtrack
// catastrophically, so Jelly's 1s regex timeout has no equivalent to port.
func matchText(text, pattern, mode string) bool {
	if text == "" || pattern == "" {
		return false
	}
	if mode == "regex" {
		re, err := regexp.Compile("(?i)" + pattern)
		if err != nil {
			return false
		}
		return re.MatchString(text)
	}
	return strings.Contains(strings.ToLower(text), strings.ToLower(pattern))
}

func conditionMatches(c ruleCondition, e *inboundEmail) bool {
	from := formatAddr(e.From)
	to := formatAddrs(e.To)
	cc := formatAddrs(e.Cc)
	switch c.CriteriaType {
	case "from_address":
		return matchText(from, c.CriteriaValue, c.MatchMode)
	case "to_address":
		return matchText(to, c.CriteriaValue, c.MatchMode)
	case "cc_bcc_address":
		return matchText(cc, c.CriteriaValue, c.MatchMode)
	case "any_address":
		return matchText(strings.Join([]string{from, to, cc}, " "), c.CriteriaValue, c.MatchMode)
	case "subject_contains":
		return matchText(e.Subject, c.CriteriaValue, c.MatchMode)
	case "body_contains":
		return matchText(e.Text, c.CriteriaValue, c.MatchMode) || matchText(e.HTML, c.CriteriaValue, c.MatchMode)
	case "anywhere_contains":
		return matchText(strings.Join([]string{from, to, cc, e.Subject, e.Text, e.HTML}, " "), c.CriteriaValue, c.MatchMode)
	}
	return false
}

func ruleMatches(r rule, e *inboundEmail) bool {
	if len(r.Conditions) == 0 {
		return false
	}
	if r.ConditionOperator == "any_conditions" {
		for _, c := range r.Conditions {
			if conditionMatches(c, e) {
				return true
			}
		}
		return false
	}
	for _, c := range r.Conditions {
		if !conditionMatches(c, e) {
			return false
		}
	}
	return true
}

// applyRules runs every active rule against a just-ingested inbound message,
// in Jelly's action order: mailbox move, assign, label, archive, forward,
// spam (± block the sender). Activities carry {"rule_id":N} so the trail
// shows the rule as actor.
func (s *Server) applyRules(convID, msgID, contactID int64, e *inboundEmail, at int64) {
	for _, r := range s.loadRules(true) {
		if !ruleMatches(r, e) {
			continue
		}
		meta, _ := json.Marshal(map[string]int64{"rule_id": r.ID})
		if r.MailboxID != 0 {
			s.db.Exec(`INSERT OR IGNORE INTO conversation_mailboxes(conversation_id,mailbox_id) VALUES(?,?)`, convID, r.MailboxID)
			if def := s.defaultMailboxID(); r.ReplaceDefault && def != 0 && def != r.MailboxID {
				s.db.Exec(`DELETE FROM conversation_mailboxes WHERE conversation_id=? AND mailbox_id=?`, convID, def)
			}
			s.logActivity(convID, "moved_mailbox", 0, r.MailboxID, string(meta), at)
		}
		if r.AssignMemberID != 0 {
			res, _ := s.db.Exec(`INSERT OR IGNORE INTO assignments(conversation_id,member_id,created_at) VALUES(?,?,?)`,
				convID, r.AssignMemberID, at)
			if n, _ := res.RowsAffected(); n > 0 {
				s.logActivity(convID, "assigned", 0, r.AssignMemberID, string(meta), at)
			}
		}
		if r.AddLabelID != 0 {
			res, _ := s.db.Exec(`INSERT OR IGNORE INTO conversation_labels(conversation_id,label_id) VALUES(?,?)`,
				convID, r.AddLabelID)
			if n, _ := res.RowsAffected(); n > 0 {
				s.logActivity(convID, "labeled", 0, r.AddLabelID, string(meta), at)
			}
		}
		if r.Archive {
			s.db.Exec(`UPDATE conversations SET status='archived', status_changed_at=? WHERE id=? AND status='open'`, at, convID)
			s.logActivity(convID, "archived", 0, 0, string(meta), at)
		}
		if r.ForwardTo != "" && !e.Forwarded {
			s.forwardMessage(convID, r, e, at)
		}
		if r.MarkSpam {
			s.db.Exec(`UPDATE conversations SET status='spam', status_changed_at=? WHERE id=?`, at, convID)
			s.logActivity(convID, "marked_spam", 0, 0, string(meta), at)
			if r.BlockContact && contactID != 0 {
				s.db.Exec(`UPDATE contacts SET blocked=1 WHERE id=?`, contactID)
				s.logActivity(convID, "contact_blocked", 0, contactID, string(meta), at)
			}
		}
	}
}

// forwardMessage relays a copy of a just-ingested message to an external
// address (Jelly's action_forward/ForwardMessageJob). The relayed copy
// carries X-Jelly-Forwarded so a copy that loops back is never re-forwarded,
// plus auto-submitted markers so the far side doesn't autorespond to it.
// Store-only mode (no Postmark token) skips it — there is nothing to relay
// with.
func (s *Server) forwardMessage(convID int64, r rule, e *inboundEmail, at int64) {
	if s.postmarkToken == "" {
		return
	}
	var fromEmail, fromName string
	s.db.QueryRow(`SELECT email,name FROM account_addresses ORDER BY id LIMIT 1`).Scan(&fromEmail, &fromName)
	if fromEmail == "" {
		return
	}
	p := &postmarkOutbound{
		From:     fmt.Sprintf("%s <%s>", firstNonEmpty(fromName, s.teamName()), fromEmail),
		To:       r.ForwardTo,
		Subject:  "Fwd: " + cleanSubject(e.Subject),
		HtmlBody: e.HTML,
		TextBody: e.Text,
	}
	addHeader(p, "X-Jelly-Forwarded", "true")
	addHeader(p, "Auto-Submitted", "auto-forwarded")
	if err := s.relayPostmark(p); err != nil {
		return // forwarding is best-effort; the message itself already landed
	}
	fmeta, _ := json.Marshal(map[string]any{"rule_id": r.ID, "forward_to": r.ForwardTo})
	s.logActivity(convID, "message_auto_forwarded", 0, 0, string(fmeta), at)
}
