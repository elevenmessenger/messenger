package main

// 🤖 Start fresh: the way on for someone who is signed in but can never open
// their saved list again (docs/accounts-and-recovery.md § Start fresh). Their
// spaces were locked with keys only their devices held, and those devices are
// gone. We can't unlock the list, so instead the account gets a new, empty one
// under a new phrase, and the old locked list is set aside for heldBlobKeep in
// case a device that opens it turns up.
//
// The server still learns nothing: it moves one opaque blob aside and stores
// another. The only things it knows are that an account started fresh, and when.
//
// Two rules the store keeps for every backend:
//   - The old list is held BEFORE the new one replaces it, so no crash or lost
//     race can leave the account with neither.
//   - The held copy is the only copy. The old list's earlier versions go too,
//     or "we keep it for 30 days, then delete it" would not be true.
//
// 🤖 A client only offers this when nothing left could open the list here: no
// passkey with a key to it, unless each one was tried and didn't open it on this
// device, and no phrase, unless the person says they have lost it (the new one
// replaces it). That is a judgement about the blob's keys map, so it is the
// client's to make; the server asks for what every key change asks for, a fresh
// ceremony proof and this session's own link token.
//
// 🤖 The held list keeps its keys map, so within the 30 days a passkey that does
// open it, used where it still works, brings the old spaces back like a device
// does. The server only ever hands an account its own held lists.

import (
	"errors"
	"log"
	"net/http"
	"time"
)

const (
	// heldBlobKeep is how long a list replaced by Start fresh is kept. The
	// person is told 30 days, on the screen where they decide.
	heldBlobKeep = 30 * 24 * time.Hour
	// heldBlobMax bounds the held copies per account; the oldest goes first.
	// More than one only happens to someone who starts fresh repeatedly.
	heldBlobMax = 5
	// heldSweepEvery is how often expired copies are deleted. Reads already
	// ignore them, so this decides only when the bytes go.
	heldSweepEvery = 24 * time.Hour
)

// errNoBlobToHold is startFresh on an account with no saved list: there is
// nothing to be locked out of, and creating a first list here would skip the
// enrolment page's rule (phraseBlob's comment).
var errNoBlobToHold = errors.New("no list to start fresh from")

// heldBlob is one list set aside by Start fresh, still locked with the keys it
// always had.
type heldBlob struct {
	ID        string
	Data      []byte
	HeldAt    int64
	ExpiresAt int64
}

// phraseFresh is POST /api/phrase/fresh: phraseRegister's request exactly, but
// the vault it carries is a NEW list rather than the open one re-sealed, so the
// old one is held instead of overwritten.
func (s *Server) phraseFresh(w http.ResponseWriter, r *http.Request) {
	s.phraseWrite(w, r, func(uid string, rec phraseRecord, blob []byte, ifMatch string) (string, error) {
		return s.store.startFresh(uid, rec, blob, ifMatch, time.Now())
	})
}

// heldBlobsHandler is GET /api/blob/held: the account's held lists, newest
// first, for a device or a passkey that may still open one. An account that never
// started fresh gets an empty list, not a 404.
func (s *Server) heldBlobsHandler(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	held, err := s.store.heldBlobs(uid, time.Now())
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	type row struct {
		ID        string `json:"id"`
		HeldAt    int64  `json:"held_at"`
		ExpiresAt int64  `json:"expires_at"`
		Blob      string `json:"blob"`
	}
	out := []row{}
	for _, h := range held {
		out = append(out, row{ID: h.ID, HeldAt: h.HeldAt, ExpiresAt: h.ExpiresAt, Blob: b64uEnc(h.Data)})
	}
	writeJSON(w, http.StatusOK, map[string]any{"held": out})
}

// heldSweepLoop deletes held lists whose 30 days are up: once at boot (home may
// not stay up for a whole day), then daily.
func (s *Server) heldSweepLoop() {
	for {
		if n, err := s.store.purgeHeldBlobs(time.Now()); err != nil {
			log.Printf("held lists: sweep: %v", err)
		} else if n > 0 {
			log.Printf("held lists: deleted %d past their 30 days", n)
		}
		time.Sleep(heldSweepEvery)
	}
}
