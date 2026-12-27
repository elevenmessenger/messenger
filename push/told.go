package main

// 🤖 One "What's new" per release note, per phone.
//
// Every space tells its admins of new release notes, so someone who is an admin
// of ten spaces was told ten times. The relay is the one place that sees all of
// those banners, so it sends the first and quietly drops the rest.
//
//   - A banner lists every note it tells of. A space that has been asleep tells
//     of several at once, and a phone may know some of them already: it is sent
//     only the ones that are new to it. The first note alone can't decide that.
//   - A note counts as told once Apple has taken the banner, and not before. The
//     others wait for that answer, so if Apple refuses the first, the next one
//     goes instead. A crash in between can repeat a note, never lose one.
//   - The space that sent a dropped banner gets the usual answer: it has nothing
//     to retry, and the phone's token is still good.
//   - Only release notes. Reports, requests to join, server updates, approvals
//     and messages never come this way.
//
// What's kept is a hash of the device token and the note's id, and the day it
// can go. Nothing says which space sent it, or that two hashes are the same
// phone, and nothing here is logged with either.

import (
	"crypto/sha256"
	"encoding/hex"
	"log"
	"strings"
	"sync"
	"time"

	"lchat/internal/apns"
)

// Long enough for a space that has been asleep for months: it announces what it
// missed when it wakes, and its admins have mostly been told by then.
const toldDays = 180

// The title when a phone is told once for all of its owner's spaces. A space
// always sends a title with its own name in it, and that one stays wherever the
// phone still gets a banner from each: no list, Web Push, or a server with its
// own Apple key. Only the relay knows which it is. "What's new in " is how an
// app from before `kind` tells release notes from the rest.
const toldTitle = "What's new in Eleven"

func (s *Server) sendBanner(deviceToken string, sandbox bool, a apns.Alert) error {
	if a.Kind != apns.KindNotes || a.Note == "" {
		return s.apns.SendAlert(deviceToken, sandbox, a)
	}
	defer s.told.lock(toldHash(deviceToken, ""))()

	listed := len(a.Notes) > 0
	if !listed {
		// A space from before the list. There may be more in it than its first
		// note, so it always goes, and only the first is known to be told.
		a.Notes = []apns.Note{{ID: a.Note}}
	} else if fresh := s.db.notTold(deviceToken, a.Notes); len(fresh) == 0 {
		return nil
	} else if len(fresh) < len(a.Notes) {
		texts := make([]string, len(fresh))
		for i, n := range fresh {
			texts[i] = n.Text
		}
		a.Body, a.Note, a.Notes = apns.CutBody(strings.Join(texts, "\n\n")), fresh[0].ID, fresh
	}
	if listed {
		a.Title = toldTitle
	}
	if err := s.apns.SendAlert(deviceToken, sandbox, a); err != nil {
		return err
	}
	s.db.setTold(deviceToken, a.Notes, time.Now())
	return nil
}

func toldHash(deviceToken, note string) string {
	h := sha256.Sum256([]byte("told\x00" + strings.ToLower(deviceToken) + "\x00" + note))
	return hex.EncodeToString(h[:])
}

// notTold is the notes this phone hasn't been told of. When the database can't
// say, that's all of them: twice is better than never.
func (db *DB) notTold(deviceToken string, notes []apns.Note) []apns.Note {
	var out []apns.Note
	for _, n := range notes {
		var told bool
		if err := db.sql.QueryRow(`SELECT EXISTS(SELECT 1 FROM told_notes WHERE hash = ? AND expires > ?)`,
			toldHash(deviceToken, n.ID), time.Now().Unix()).Scan(&told); err != nil {
			log.Printf("told: read: %v", err)
		}
		if !told {
			out = append(out, n)
		}
	}
	return out
}

func (db *DB) setTold(deviceToken string, notes []apns.Note, now time.Time) {
	const day = 24 * 60 * 60
	expires := (now.Unix()/day + toldDays + 1) * day
	if _, err := db.sql.Exec(`DELETE FROM told_notes WHERE expires <= ?`, now.Unix()); err != nil {
		log.Printf("told: clear: %v", err)
	}
	for _, n := range notes {
		if _, err := db.sql.Exec(`INSERT INTO told_notes(hash, expires) VALUES(?, ?)
			ON CONFLICT(hash) DO UPDATE SET expires = excluded.expires`, toldHash(deviceToken, n.ID), expires); err != nil {
			log.Printf("told: write: %v", err)
		}
	}
}

// phoneLocks is a lock per phone, there only while someone holds or wants it.
type phoneLocks struct {
	mu sync.Mutex
	m  map[string]*phoneLock
}

type phoneLock struct {
	sync.Mutex
	users int
}

func (p *phoneLocks) lock(key string) (unlock func()) {
	p.mu.Lock()
	if p.m == nil {
		p.m = map[string]*phoneLock{}
	}
	l := p.m[key]
	if l == nil {
		l = &phoneLock{}
		p.m[key] = l
	}
	l.users++
	p.mu.Unlock()
	l.Lock()
	return func() {
		l.Unlock()
		p.mu.Lock()
		if l.users--; l.users == 0 {
			delete(p.m, key)
		}
		p.mu.Unlock()
	}
}
