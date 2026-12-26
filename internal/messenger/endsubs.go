package messenger

// 🤖 When somebody stops being in a paid access level because an admin took
// them out of it, removed them from the space, or deleted the level, what they
// pay for it has to stop too: straight away, and with no refund (Paul,
// 2026-12-26). Without this Stripe goes on charging them for something they no
// longer have.
//
// The row that says which subscription it was goes in the same moment, so the
// subscription is written to ending_subs in the same transaction, with the
// Stripe account it's on. It's cancelled right after. If Stripe can't be
// reached, it's tried again every hour, whenever the space starts, and whenever
// Stripe mentions it, until Stripe says it's gone. The rows are kept: a late or
// repeated message about one of these must not let the person back in.
//
// One sold before the account was written down has it guessed: the one the space
// uses now, which may not be where it was sold. When Stripe has never heard of a
// subscription there, that says nothing about it having ended, so it stays on the
// list, and the log asks for a person to look.
//
// A one-time purchase has nothing to cancel, and is left out.

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"time"

	"lchat/internal/httpjson"
	"lchat/internal/tokens"
)

const endingSubsTable = `
CREATE TABLE IF NOT EXISTS ending_subs (
  ext_sub   TEXT PRIMARY KEY,
  account   TEXT NOT NULL,             -- the Stripe account it's on, or platformAccount; '' = whichever is used now
  guessed   INTEGER NOT NULL DEFAULT 0, -- 1 = that account was never written down for it
  queued_at INTEGER NOT NULL,
  tries     INTEGER NOT NULL DEFAULT 0,
  logged_at INTEGER NOT NULL DEFAULT 0, -- when the log last said it couldn't be done
  gone_at   INTEGER NOT NULL DEFAULT 0 -- when Stripe said it had ended
);`

// queueSubs goes in front of every DELETE FROM user_tiers that an admin caused,
// in its transaction, with the same condition. It takes a subscription whoever
// put the person in the level: an admin may have, as well as them paying.
const queueSubs = `INSERT OR IGNORE INTO ending_subs(ext_sub, account, guessed, queued_at)
 SELECT ext_sub, ext_account, ext_account = '' OR ext_account_guessed, CAST(strftime('%s', 'now') AS INTEGER)
 FROM user_tiers WHERE COALESCE(ext_sub, '') != '' AND COALESCE(lifetime, 0) = 0 AND `

// removeFromTier takes a member out of a level, their key to it included, and
// ends what they pay for it. Like removeThreadMember, this is service-level
// revocation: the key isn't changed, so a device that has it keeps what it has
// (docs/community-and-tiers.md § revocation).
func (db *DB) removeFromTier(tierID, userID string) error {
	return db.inOrder([]string{
		queueSubs + "tier_id = ? AND user_id = ?",
		"DELETE FROM user_tiers WHERE tier_id = ? AND user_id = ?",
		"DELETE FROM tier_keys WHERE tier_id = ? AND user_id = ?",
	}, tierID, userID)
}

// unassignTier is the same for a membership whose subscription has run out or
// moved to another level, so there's nothing to end.
func (db *DB) unassignTier(tierID, userID string) error {
	return db.inOrder([]string{
		"DELETE FROM user_tiers WHERE tier_id = ? AND user_id = ?",
		"DELETE FROM tier_keys WHERE tier_id = ? AND user_id = ?",
	}, tierID, userID)
}

// deleteTier removes the tier, its memberships and its key rows, and ends what
// everyone paid for it. Callers must refuse deletion while any thread is gated
// on this level (tierGatesThreads): a gated group's open_key is wrapped under
// this key, and for self-serve joiners that wrap is their ONLY key source, so
// deleting it would seal the group's name and history on their devices for good.
func (db *DB) deleteTier(id string) error {
	return db.inOrder([]string{
		queueSubs + "tier_id = ?",
		"DELETE FROM tier_keys WHERE tier_id = ?",
		"DELETE FROM user_tiers WHERE tier_id = ?",
		"DELETE FROM tiers WHERE id = ?",
	}, id)
}

// inOrder runs statements that all take the same arguments, all or none.
func (db *DB) inOrder(queries []string, args ...any) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, q := range queries {
		if _, err := tx.Exec(q, args...); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// queueSub is queueSubs for one that never got a row here (endLate).
func (db *DB) queueSub(extSub, account string) error {
	_, err := db.sql.Exec("INSERT OR IGNORE INTO ending_subs(ext_sub, account, guessed, queued_at) VALUES(?, ?, ?, ?)", extSub, account, account == "", time.Now().Unix())
	return err
}

// subEnding: this subscription's end was decided here, and whether Stripe has
// said it's gone.
func (db *DB) subEnding(extSub string) (ending, gone bool, err error) {
	err = db.sql.QueryRow("SELECT gone_at > 0 FROM ending_subs WHERE ext_sub = ?", extSub).Scan(&gone)
	if errors.Is(err, sql.ErrNoRows) {
		return false, false, nil
	}
	return err == nil, gone, err
}

func (db *DB) subGone(extSub string) error {
	_, err := db.sql.Exec("UPDATE ending_subs SET gone_at = ? WHERE ext_sub = ? AND gone_at = 0", time.Now().Unix(), extSub)
	return err
}

type endingSub struct {
	extSub, account string
	guessed         bool
	tries           int
	loggedAt        int64
}

// subsToEnd lists those still to end, the least often tried first, so one that
// never works can't keep the others waiting.
func (db *DB) subsToEnd() ([]endingSub, error) {
	rows, err := db.sql.Query("SELECT ext_sub, account, guessed, tries, logged_at FROM ending_subs WHERE gone_at = 0 ORDER BY tries, queued_at")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []endingSub
	for rows.Next() {
		var e endingSub
		if err := rows.Scan(&e.extSub, &e.account, &e.guessed, &e.tries, &e.loggedAt); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// rememberAccount writes the Stripe account beside the subscriptions that have
// none yet. Called before the space moves to another account, which leaves the
// old one's subscriptions running there. It's the best guess there is, and marked
// as one: the space may have moved before this was kept, too.
func (db *DB) rememberAccount(account string) error {
	return db.inOrder([]string{
		"UPDATE user_tiers SET ext_account = ?, ext_account_guessed = 1 WHERE COALESCE(ext_sub, '') != '' AND ext_account = ''",
		"UPDATE ending_subs SET account = ? WHERE account = '' AND gone_at = 0",
	}, account)
}

// accountKnown: Stripe has just mentioned this one on that account, so there's
// nothing left to guess.
func (db *DB) accountKnown(extSub, account string) error {
	_, err := db.sql.Exec("UPDATE ending_subs SET account = ?, guessed = 0 WHERE ext_sub = ? AND guessed = 1 AND ? != ''", account, extSub, account)
	return err
}

// billingSpaceID marks this space's own checkouts. Every space hears about
// every checkout on a Stripe account, and two spaces may share one, so without
// a mark this space can't tell its own late payer from the other's member.
func (db *DB) billingSpaceID() (string, error) {
	if v, _, err := db.getConfig("billing_space_id"); err != nil || v != "" {
		return v, err
	}
	id, err := tokens.New()
	if err != nil {
		return "", err
	}
	// Whichever of two first checkouts got here first.
	if _, err := db.sql.Exec("INSERT OR IGNORE INTO config(key, value) VALUES('billing_space_id', ?)", id); err != nil {
		return "", err
	}
	v, _, err := db.getConfig("billing_space_id")
	return v, err
}

// ---- ending them ----

// endSubs asks Stripe to end each subscription that's still to end, and
// returns how many are now gone. Five in a row that don't work mean Stripe
// can't be reached, and the rest wait for the next time.
func (s *Server) endSubs() int {
	s.endingSubs.Lock()
	defer s.endingSubs.Unlock()
	todo, err := s.db.subsToEnd()
	if err != nil || s.pay == nil {
		return 0
	}
	gone, failed := 0, 0
	for _, e := range todo {
		account := e.account
		if account == "" {
			account = s.pay.Account() // platformAccount when Eleven takes the payments
		}
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		err := s.pay.End(ctx, account, e.extSub)
		cancel()
		if errors.Is(err, errBillingOff) {
			return gone // no Stripe key on this server at the moment
		}
		unknown := errors.Is(err, errNoSuchSub)
		if unknown && !e.guessed {
			err = nil // it was sold there, and isn't there any more
		}
		if err == nil && s.db.subGone(e.extSub) == nil {
			gone, failed = gone+1, 0
			continue
		}
		s.stillToEnd(e, account, unknown, err)
		if unknown {
			failed = 0 // Stripe did answer
		} else if failed++; failed == 5 {
			break
		}
	}
	return gone
}

// stillToEnd counts a try that didn't work and logs it: each of the first three,
// then once a day, since some can never work.
func (s *Server) stillToEnd(e endingSub, account string, unknown bool, err error) {
	now, logged := time.Now().Unix(), e.loggedAt
	if e.tries < 3 || now-logged >= 24*60*60 {
		logged = now
		if unknown {
			log.Printf("subscriptions: SOMEONE HAS TO LOOK: %s should have ended, but Stripe account %q doesn't have it, and that account was only a guess. It may be on another one this space has used, and still be charged for. Find it in Stripe and cancel it there.", e.extSub, account)
		} else {
			log.Printf("subscriptions: %s couldn't be ended (try %d), trying again within the hour: %v", e.extSub, e.tries+1, err)
		}
	}
	s.db.sql.Exec("UPDATE ending_subs SET tries = tries + 1, logged_at = ? WHERE ext_sub = ?", logged, e.extSub)
}

// endSubsSoon does it without keeping the admin waiting. However often it's
// asked, at most one run is under way and one waiting.
func (s *Server) endSubsSoon() {
	if !s.endingSoon.CompareAndSwap(false, true) {
		return
	}
	go func() {
		s.endingSubs.Lock() // until the run before this one is done
		s.endingSoon.Store(false)
		s.endingSubs.Unlock()
		s.endSubs()
	}()
}

// endedHere deals with a message about a subscription whose end was decided
// here, and says whether it was one. It never lets anybody back in.
func (s *Server) endedHere(ev SubEvent) (bool, error) {
	if ev.ExtSub == "" {
		return false, nil
	}
	ending, gone, err := s.db.subEnding(ev.ExtSub)
	if err != nil || !ending {
		return false, err
	}
	if ev.Deleted {
		return true, s.db.subGone(ev.ExtSub)
	}
	if err := s.db.accountKnown(ev.ExtSub, ev.Account); err != nil {
		return true, err
	}
	if !gone {
		s.endSubsSoon() // Stripe can be reached, by the look of it
	}
	return true, nil
}

// endLate is for a checkout that was finished after the person had left the
// space or the level had been deleted: they'd pay and get nothing. Only this
// space's own, and only while there's something to end.
func (s *Server) endLate(ev SubEvent) error {
	if ev.ExtSub == "" || ev.Deleted || ev.SpaceID == "" {
		return nil
	}
	if own, err := s.db.billingSpaceID(); err != nil || own != ev.SpaceID {
		return err
	}
	if ev.Lifetime {
		log.Printf("subscriptions: %s paid once for a level after leaving it, or after it was deleted. Nothing is refunded automatically.", ev.ExtSub)
		return nil
	}
	if err := s.db.queueSub(ev.ExtSub, ev.Account); err != nil {
		return err
	}
	s.endSubsSoon()
	return nil
}

// ---- Stripe ----

func (p *stripeConnect) Account() string { return p.connectAccount() }
func (p *stripeConnect) End(ctx context.Context, account, extSub string) error {
	return endStripeSub(ctx, p.client, p.apiBase, p.key, account, extSub)
}

// platformAccount stands for Eleven's own Stripe account, where managed payments
// run. Stripe is asked about that one by naming none.
const platformAccount = "platform"

func (p *stripePlatform) Account() string { return platformAccount }
func (p *stripePlatform) End(ctx context.Context, account, extSub string) error {
	return endStripeSub(ctx, p.client, p.apiBase, p.key, account, extSub)
}

var errNoSuchSub = errors.New("stripe: no such subscription on this account")

// endStripeSub cancels a subscription now. Nothing is refunded and no last
// invoice is made: that's what Stripe does unless it's asked to. nil means it's
// gone, whoever ended it. errNoSuchSub: this account has never had it.
func endStripeSub(ctx context.Context, client *http.Client, apiBase, key, account, extSub string) error {
	if account == "" {
		return errors.New("the Stripe account it's on isn't known")
	}
	call := func(method string) (int, string, error) {
		req, err := http.NewRequestWithContext(ctx, method, apiBase+"/v1/subscriptions/"+url.PathEscape(extSub), nil)
		if err != nil {
			return 0, "", err
		}
		req.Header.Set("Authorization", "Bearer "+key)
		if account != platformAccount {
			req.Header.Set("Stripe-Account", account)
		}
		resp, err := client.Do(req)
		if err != nil {
			return 0, "", err
		}
		defer resp.Body.Close()
		var body struct {
			Status string `json:"status"`
			Error  struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&body); err != nil {
			return 0, "", fmt.Errorf("stripe: HTTP %d (unparseable body)", resp.StatusCode)
		}
		if body.Error.Code != "" {
			return resp.StatusCode, body.Error.Code, nil
		}
		return resp.StatusCode, body.Status, nil
	}
	ended := func(code int, what string) bool {
		return code == http.StatusOK && (what == "canceled" || what == "incomplete_expired")
	}
	code, what, err := call("DELETE")
	if err != nil || ended(code, what) {
		return err
	}
	// One that had ended already is refused. So ask how it is now.
	if code, what, err = call("GET"); err != nil || ended(code, what) {
		return err
	}
	if code == http.StatusNotFound && what == "resource_missing" {
		return errNoSuchSub
	}
	return fmt.Errorf("stripe: HTTP %d: %s", code, what)
}

// ---- the admin's side ----

func (s *Server) deleteTierHandler(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	if _, ok := s.tierAdmin(w, body.Token); !ok {
		return
	}
	id := r.PathValue("id")
	// A level that still gates groups can't be deleted: those groups' keys
	// are wrapped under it forever, and for self-serve joiners that wrap is
	// their only key source (see deleteTier's comment).
	if n := s.db.tierGatesThreads(id); n > 0 {
		httpjson.Error(w, http.StatusConflict, "this level still limits groups")
		return
	}
	if err := s.leaving(func() error { return s.db.deleteTier(id) }); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) postTierRemove(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token  string `json:"token"`
		UserID string `json:"user_id"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.tierAdmin(w, body.Token)
	if !ok {
		return
	}
	if err := s.leaving(func() error { return s.db.removeFromTier(r.PathValue("id"), body.UserID) }); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	// Taking an access level away is a moderation-grade action (the "demote"
	// rung on the ladder, issue #578) — record it.
	s.db.addAudit(uid, "level.removed", body.UserID, "", "", r.PathValue("id"))
	s.prodTiersChanged(body.UserID)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// leaving runs a change that takes people out of levels, and then ends what
// they paid. Not while a message from Stripe is being dealt with: that one may
// have looked the person up already, and would put them back.
func (s *Server) leaving(change func() error) error {
	s.subFold.Lock()
	err := change()
	s.subFold.Unlock()
	if err == nil {
		s.endSubsSoon()
	}
	return err
}
