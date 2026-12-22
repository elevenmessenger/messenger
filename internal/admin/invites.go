package admin

// 🤖 Inviting someone: one link that lets one new person start one space.
//
// Home makes the invite, sends the email and keeps the daily limit
// (home/invitesend.go); this side asks, with a key that can do only that, and
// keeps the list. Every request is written down before it's made, so nothing
// can go out that the list doesn't show. The list has the person's first name,
// so an operator can tell the invitations apart. Their email address goes
// straight through to home and is never written here.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/mail"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"lchat/internal/homeinvite"
	"lchat/internal/httpjson"
)

type inviter struct {
	url, key string
	http     *http.Client
}

// newInviter: neither setting = no invitations here (nil); one alone is a slip.
func newInviter(homeURL, key string) (*inviter, error) {
	if homeURL == "" && key == "" {
		return nil, nil
	}
	if !strings.HasPrefix(homeURL, "http") || key == "" {
		return nil, errors.New("LCHAT_ADMIN_HOME_URL and LCHAT_ADMIN_INVITE_KEY go together: home's address, and the key it lets send invites")
	}
	return &inviter{url: strings.TrimRight(homeURL, "/") + homeinvite.Path, key: key, http: &http.Client{Timeout: 30 * time.Second}}, nil
}

// call asks home, and turns a refusal into an error with home's reason in it.
func (i *inviter) call(ctx context.Context, method, query string, in, out any) error {
	var body io.Reader
	if in != nil {
		raw, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, i.url+query, body)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+i.key)
	res, err := i.http.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	answer := json.NewDecoder(io.LimitReader(res.Body, 1<<20))
	if res.StatusCode == http.StatusOK {
		return answer.Decode(out)
	}
	var why struct {
		Error string `json:"error"`
	}
	_ = answer.Decode(&why)
	return refusal{res.StatusCode, why.Error}
}

// refusal is home saying no: nothing was sent.
type refusal struct {
	status int
	why    string
}

func (r refusal) Error() string { return fmt.Sprintf("home answered %d %s", r.status, r.why) }

// ---- the list --------------------------------------------------------------------

const inviteTable = `CREATE TABLE IF NOT EXISTS invites (
	seq INTEGER PRIMARY KEY AUTOINCREMENT,
	name TEXT NOT NULL,                  -- first name only
	operator TEXT NOT NULL,              -- who sent it
	how TEXT NOT NULL,                   -- 'email' or 'link'
	created_at INTEGER NOT NULL,
	state TEXT NOT NULL DEFAULT 'asked', -- 'asked' until home answers, then 'sent' or 'refused'
	id TEXT NOT NULL DEFAULT '',         -- home's id for it; not the link
	expires_at INTEGER NOT NULL DEFAULT 0,
	used INTEGER NOT NULL DEFAULT 0)`

type invite struct {
	Seq                    int64
	Name, Operator, How    string
	State, ID              string
	CreatedAt, ExpiresAt   int64
	Used                   bool
	Sent, Status, Tone, By string // as the page writes them
}

func (db *store) logInvite(name, operator, how string, now time.Time) (int64, error) {
	res, err := db.sql.Exec(`INSERT INTO invites (name, operator, how, created_at) VALUES (?, ?, ?, ?)`, name, operator, how, now.Unix())
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func (db *store) settleInvite(seq int64, state string, sent homeinvite.Sent) error {
	_, err := db.sql.Exec(`UPDATE invites SET state = ?, id = ?, expires_at = ? WHERE seq = ?`, state, sent.ID, sent.Expires, seq)
	return err
}

func (db *store) invites(limit int) ([]invite, error) {
	rows, err := db.sql.Query(`SELECT seq, name, operator, how, created_at, state, id, expires_at, used
		FROM invites ORDER BY seq DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []invite
	for rows.Next() {
		var v invite
		if err := rows.Scan(&v.Seq, &v.Name, &v.Operator, &v.How, &v.CreatedAt, &v.State, &v.ID, &v.ExpiresAt, &v.Used); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

// refreshInvites asks home which of the open invitations have been used. One
// that expired is asked about for a day more, in case it was used at the last
// minute, and then left alone.
func (s *server) refreshInvites(ctx context.Context) error {
	rows, err := s.db.sql.Query(`SELECT id FROM invites WHERE state = 'sent' AND used = 0 AND expires_at > ? ORDER BY seq DESC LIMIT ?`,
		s.now().Add(-24*time.Hour).Unix(), homeinvite.MaxIDs)
	if err != nil {
		return err
	}
	q := url.Values{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		q.Add("id", id)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil || len(q) == 0 {
		return err
	}
	var got homeinvite.Used
	if err := s.inviter.call(ctx, "GET", "?"+q.Encode(), nil, &got); err != nil {
		return err
	}
	for _, id := range got.Used {
		if _, err := s.db.sql.Exec(`UPDATE invites SET used = 1 WHERE id = ?`, id); err != nil {
			return err
		}
	}
	return nil
}

// expiringInvites counts the ones that run out within a week, still unused.
func (db *store) expiringInvites(now time.Time) (n int, err error) {
	err = db.sql.QueryRow(`SELECT count(*) FROM invites WHERE state = 'sent' AND used = 0 AND expires_at BETWEEN ? AND ?`,
		now.Unix(), now.AddDate(0, 0, 7).Unix()).Scan(&n)
	return n, err
}

// ---- pages -----------------------------------------------------------------------

func (s *server) invitationsPage(w http.ResponseWriter, r *http.Request, op operator) {
	unchecked := s.refreshInvites(r.Context())
	if unchecked != nil {
		log.Printf("admin: which invitations are used: %v", unchecked)
	}
	list, err := s.db.invites(500)
	if err != nil {
		log.Printf("admin: invitations: %v", err)
		http.Error(w, "Something went wrong.", http.StatusInternalServerError)
		return
	}
	now := s.now()
	for i := range list {
		v := &list[i]
		v.Sent, v.By = shortDate(v.CreatedAt, now), v.Operator
		if o, ok := s.operator(v.Operator); ok {
			v.By = o.FirstName()
		}
		switch {
		case v.State == "refused":
			v.Status, v.Tone = "Not sent", "bad"
		case v.State == "asked":
			v.Status, v.Tone = "May not have been sent", "bad"
		case v.Used:
			v.Status, v.Tone = "Started a space", "ok"
		case v.ExpiresAt <= now.Unix():
			v.Status, v.Tone = "Expired", "bad"
		default:
			v.Status = "Not used yet"
		}
	}
	s.show(w, http.StatusOK, "invitations.html", view{Title: "Invitations", Section: "invitations", Operator: op,
		Data: map[string]any{"List": list, "Unchecked": unchecked != nil}})
}

func (s *server) invitePage(w http.ResponseWriter, _ *http.Request, op operator) {
	s.show(w, http.StatusOK, "invite.html", view{Title: "Invite someone", Section: "invitations", UpPath: "/invitations", UpName: "Invitations",
		Operator: op, Data: map[string]any{"MaxName": homeinvite.MaxName, "MaxNote": homeinvite.MaxNote}})
}

// inviteSend is the form's POST. Answers {"link": …} when there was no email
// address, {} when it was sent, and {"error": <reason>} otherwise.
func (s *server) inviteSend(w http.ResponseWriter, r *http.Request, op operator) {
	var in homeinvite.Request
	if json.NewDecoder(r.Body).Decode(&in) != nil {
		httpjson.Error(w, http.StatusBadRequest, homeinvite.ErrBadRequest)
		return
	}
	in.Name, in.Email, in.Note, in.From = strings.TrimSpace(in.Name), strings.TrimSpace(in.Email), strings.TrimSpace(in.Note), op.FirstName()
	how := "link"
	if in.Email != "" {
		how = "email"
		if a, err := mail.ParseAddress(in.Email); err != nil || a.Address != in.Email {
			httpjson.Error(w, http.StatusBadRequest, "email")
			return
		}
	}
	if n := utf8.RuneCountInString(in.Name); n == 0 || n > homeinvite.MaxName || strings.Contains(in.Name, "@") {
		httpjson.Error(w, http.StatusBadRequest, "name")
		return
	}
	seq, err := s.db.logInvite(in.Name, op.Email, how, s.now())
	if err != nil {
		s.fail(w, "invitation", err)
		return
	}
	var sent homeinvite.Sent
	err = s.inviter.call(r.Context(), "POST", "", in, &sent)
	var no refusal
	switch {
	case err == nil:
		err = s.db.settleInvite(seq, "sent", sent)
	case errors.As(err, &no) && no.status < 500 || no.why == homeinvite.ErrNotSent:
		log.Printf("admin: invitation %d by %s refused: %v", seq, op.Name, err)
		if err := s.db.settleInvite(seq, "refused", homeinvite.Sent{}); err != nil {
			s.fail(w, "invitation", err)
			return
		}
		httpjson.Error(w, http.StatusBadGateway, no.why)
		return
	default: // no clear answer: it may have gone, and the list says so
		log.Printf("admin: invitation %d by %s: %v", seq, op.Name, err)
		httpjson.Error(w, http.StatusBadGateway, "unclear")
		return
	}
	if err != nil {
		s.fail(w, "invitation", err)
		return
	}
	log.Printf("admin: invitation %d by %s, %s", seq, op.Name, how)
	httpjson.Write(w, http.StatusOK, map[string]string{"link": sent.Link})
}
