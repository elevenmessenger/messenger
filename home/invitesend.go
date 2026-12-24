package main

// 🤖 Sending space invites for Eleven's admin (internal/admin). An operator
// could already mint one on their own machine (spaceinvite.go); this is the
// door for a web page, so it is made as narrow as it can be:
//
//   - Its key (LCHAT_HOME_INVITE_SEND_KEY_SHA256, only the hash is here) opens
//     this route and nothing else. The signing key stays in home: whoever
//     holds the admin's key can ask for an invite, never make one.
//   - An invite made here lets ONE account start ONE space, for up to 30 days.
//   - Home counts them, LCHAT_HOME_INVITE_DAILY a day (20 unless set), so the
//     limit holds even if the admin site is broken into.
//   - Every one is logged, without who it was for.
//
// The recipient's address is used for the one send and then dropped, like a
// sign-in code's (email.go). Unset, the route 404s like any unknown path.

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"net/mail"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"

	"lchat/internal/homeinvite"
)

const (
	inviteSendKeyEnv   = "LCHAT_HOME_INVITE_SEND_KEY_SHA256"
	inviteDailyEnv     = "LCHAT_HOME_INVITE_DAILY"
	inviteReplyEnv     = "LCHAT_HOME_INVITE_REPLY_TO"
	inviteDailyDefault = 20
	inviteDailyMax     = 200 // taking a place walks the day's places in order
)

//go:embed invite_email.html
var inviteEmailHTML string

var (
	inviteEmailTmpl = template.Must(template.New("invite").Parse(inviteEmailHTML))
	inviteIDRe      = regexp.MustCompile(`^[A-Za-z0-9_-]{12}$`) // a nonce, spaceinvite.go
)

type inviteSender struct {
	keyHash []byte
	daily   int
	replyTo string // who reads the answers; "" = the address it's sent from
}

// newInviteSender reads the settings; nil = off.
func newInviteSender() (*inviteSender, error) {
	raw := os.Getenv(inviteSendKeyEnv)
	if raw == "" {
		return nil, nil
	}
	is := &inviteSender{keyHash: parseSupportKeyHash(raw), daily: inviteDailyDefault}
	if is.keyHash == nil {
		return nil, fmt.Errorf("%s must be a hex SHA-256", inviteSendKeyEnv)
	}
	if v := os.Getenv(inviteDailyEnv); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > inviteDailyMax {
			return nil, fmt.Errorf("%s must be 1 to %d", inviteDailyEnv, inviteDailyMax)
		}
		is.daily = n
	}
	if v := os.Getenv(inviteReplyEnv); v != "" {
		a, err := mail.ParseAddress(v)
		if err != nil {
			return nil, fmt.Errorf("%s must be an email address", inviteReplyEnv)
		}
		is.replyTo = a.Address
	}
	return is, nil
}

// inviteSendGate answers the request itself unless it carries the admin's key.
func (s *Server) inviteSendGate(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.inviteSend == nil || s.spaceInvites == nil {
			http.NotFound(w, r)
			return
		}
		got := sha256.Sum256([]byte(bearerToken(r)))
		if subtle.ConstantTimeCompare(got[:], s.inviteSend.keyHash) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		next(w, r)
	}
}

func (s *Server) inviteSendHandler(w http.ResponseWriter, r *http.Request) {
	refuse := func(status int, why string) { writeJSON(w, status, map[string]any{"error": why}) }
	var in homeinvite.Request
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&in) != nil {
		refuse(http.StatusBadRequest, homeinvite.ErrBadRequest)
		return
	}
	in.Name, in.From, in.Note = oneLine(in.Name), oneLine(in.From), strings.TrimSpace(in.Note)
	email, emailOK := inviteEmail(in.Email)
	if in.Name == "" || in.From == "" || in.Days < 1 || in.Days > homeinvite.MaxDays ||
		len([]rune(in.Name)) > homeinvite.MaxName || len([]rune(in.From)) > homeinvite.MaxName ||
		len([]rune(in.Note)) > homeinvite.MaxNote || (in.Email != "" && !emailOK) {
		refuse(http.StatusBadRequest, homeinvite.ErrBadRequest)
		return
	}
	if email != "" && s.mail == nil {
		refuse(http.StatusBadGateway, homeinvite.ErrNotSent)
		return
	}
	now := time.Now()
	switch ok, err := s.takeInvitePlace(now); {
	case err != nil:
		log.Printf("invite send: count: %v", err)
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	case !ok:
		log.Printf("invite send: refused, all %d for today are used", s.inviteSend.daily)
		refuse(http.StatusTooManyRequests, homeinvite.ErrDailyLimit)
		return
	}
	expires := now.Add(time.Duration(in.Days) * 24 * time.Hour)
	code, err := s.spaceInvites.mint(expires)
	if err != nil {
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	}
	id, _, _, err := s.spaceInvites.verify(code, now)
	if err != nil {
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	}
	link := s.origin + "/s/" + code + "#" + urlFragmentEscape(in.Name)
	out := homeinvite.Sent{ID: id, Expires: expires.Unix()}
	how := "sent by email"
	if email == "" {
		out.Link, how = link, "given as a link"
	} else if err := s.mailInvite(email, link, in); err != nil {
		// The place stays taken: a limit that failures handed back would be
		// no limit on sending.
		log.Printf("invite send: %s: %v", id, err)
		refuse(http.StatusBadGateway, homeinvite.ErrNotSent)
		return
	}
	log.Printf("invite send: %s %s, works for %d day(s)", id, how, in.Days)
	writeJSON(w, http.StatusOK, out)
}

// inviteUsedHandler says which of the asked-about invites have been used, and
// not by whom.
func (s *Server) inviteUsedHandler(w http.ResponseWriter, r *http.Request) {
	ids := r.URL.Query()["id"]
	if len(ids) > homeinvite.MaxIDs {
		http.Error(w, "too many", http.StatusBadRequest)
		return
	}
	out := homeinvite.Used{Used: []string{}}
	for _, id := range ids {
		if !inviteIDRe.MatchString(id) {
			http.Error(w, "bad id", http.StatusBadRequest)
			return
		}
		used, err := s.store.spaceInviteUsed(id)
		if err != nil {
			http.Error(w, "db error", http.StatusInternalServerError)
			return
		}
		if used {
			out.Used = append(out.Used, id)
		}
	}
	writeJSON(w, http.StatusOK, out)
}

// takeInvitePlace claims one of today's places, false when none is left. A
// place is the same write-once record that makes an invite single-use, so the
// count holds across restarts and copies of home with nothing new to store.
func (s *Server) takeInvitePlace(now time.Time) (bool, error) {
	var b [12]byte
	if _, err := rand.Read(b[:]); err != nil {
		return false, err
	}
	me := "place:" + base64.RawURLEncoding.EncodeToString(b[:])
	for i := range s.inviteSend.daily {
		owner, err := s.store.redeemSpaceInvite(fmt.Sprintf("sent-%s-%d", now.UTC().Format(time.DateOnly), i), me)
		if err != nil {
			return false, err
		}
		if owner == me {
			return true, nil
		}
	}
	return false, nil
}

func (s *sqliteStore) spaceInviteUsed(nonce string) (bool, error) {
	var n int
	err := s.sql.QueryRow(`SELECT count(*) FROM space_invite_redemptions WHERE nonce = ?`, nonce).Scan(&n)
	return n > 0, err
}

func (s *s3Store) spaceInviteUsed(nonce string) (bool, error) {
	_, found, err := s.getPointer(s.spaceInviteKey(nonce))
	return found, err
}

// oneLine drops line breaks and other control characters.
func oneLine(v string) string {
	return strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, v))
}

// ---- the email -----------------------------------------------------------------

func (s *Server) mailInvite(to, link string, in homeinvite.Request) error {
	works := fmt.Sprintf("%d days", in.Days)
	if in.Days == 1 {
		works = "1 day"
	}
	title := in.Name + ", you’re invited to start a space on Eleven"
	fine := "This link is just for you. It works for " + works + ". If you weren’t expecting it, you can ignore this email."
	var html bytes.Buffer
	if err := inviteEmailTmpl.Execute(&html, map[string]any{
		"Title": title, "Note": strings.Split(strings.ReplaceAll(in.Note, "\r\n", "\n"), "\n"), "HasNote": in.Note != "",
		"From": in.From, "Link": link, "Fine": fine, "Icon": s.origin + "/static/icon-192.png",
	}); err != nil {
		return err
	}
	text := title + "\n\n"
	if in.Note != "" {
		text += in.Note + "\n\n"
	}
	text += in.From + ", from Eleven\n\nStart your space:\n" + link + "\n\n" + fine + "\n"
	return s.mail.sendHTML(to, in.From+" invited you to Eleven", text, html.String(), s.inviteSend.replyTo)
}
