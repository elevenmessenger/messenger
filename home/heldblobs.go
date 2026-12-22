package main

// 🤖 The store half of Start fresh (startfresh.go), for both backends.

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
)

// newHeldID names a held list: when it expires, then enough randomness to be
// unique. The expiry sits in the name so the object store can sweep by
// listing, without reading anyone's list or account record.
func newHeldID(now time.Time) (id string, expires int64, err error) {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", 0, err
	}
	expires = now.Add(heldBlobKeep).Unix()
	return fmt.Sprintf("%d-%s", expires, hex.EncodeToString(b[:])), expires, nil
}

func heldExpiry(id string) (int64, bool) {
	exp, _, ok := strings.Cut(id, "-")
	if !ok {
		return 0, false
	}
	n, err := strconv.ParseInt(exp, 10, 64)
	return n, err == nil
}

// ---- sqlite ---------------------------------------------------------------------

const heldBlobsSchema = `
-- 🤖 Lists set aside by Start fresh (startfresh.go): still locked, deleted
-- once expires_at passes.
CREATE TABLE IF NOT EXISTS held_blobs (
  id         TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL,
  data       BLOB NOT NULL,
  held_at    INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS held_blobs_user ON held_blobs(user_id, held_at);`

// startFresh is one transaction: hold the current list, swap in the new one
// with its phrase, drop the old list's history.
func (db *sqliteStore) startFresh(uid string, rec phraseRecord, blob []byte, ifMatch string, now time.Time) (string, error) {
	want, err := strconv.ParseInt(ifMatch, 10, 64)
	if err != nil || want < 0 {
		return "", errBadVersion
	}
	id, expires, err := newHeldID(now)
	if err != nil {
		return "", err
	}
	tx, err := db.sql.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`INSERT INTO held_blobs(id, user_id, data, held_at, expires_at)
		SELECT ?, user_id, data, ?, ? FROM blobs WHERE user_id = ? ORDER BY version DESC LIMIT 1`,
		id, now.Unix(), expires, uid)
	if err != nil {
		return "", err
	}
	if n, err := res.RowsAffected(); err != nil {
		return "", err
	} else if n == 0 {
		return "", errNoBlobToHold
	}
	version, err := setPhraseTx(tx, uid, rec, blob, want)
	if err != nil {
		return version, err
	}
	if _, err := tx.Exec(`DELETE FROM blobs WHERE user_id = ? AND version <= ?`, uid, want); err != nil {
		return "", err
	}
	if _, err := tx.Exec(`DELETE FROM held_blobs WHERE user_id = ? AND id NOT IN
		(SELECT id FROM held_blobs WHERE user_id = ? ORDER BY held_at DESC, rowid DESC LIMIT ?)`, uid, uid, heldBlobMax); err != nil {
		return "", err
	}
	return version, tx.Commit()
}

func (db *sqliteStore) heldBlobs(uid string, now time.Time) ([]heldBlob, error) {
	rows, err := db.sql.Query(`SELECT id, data, held_at, expires_at FROM held_blobs
		WHERE user_id = ? AND expires_at > ? ORDER BY held_at DESC, rowid DESC`, uid, now.Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []heldBlob
	for rows.Next() {
		var h heldBlob
		if err := rows.Scan(&h.ID, &h.Data, &h.HeldAt, &h.ExpiresAt); err != nil {
			return nil, err
		}
		out = append(out, h)
	}
	return out, rows.Err()
}

func (db *sqliteStore) purgeHeldBlobs(now time.Time) (int, error) {
	res, err := db.sql.Exec(`DELETE FROM held_blobs WHERE expires_at <= ?`, now.Unix())
	if err != nil {
		return 0, err
	}
	n, err := res.RowsAffected()
	return int(n), err
}

// ---- the object store -------------------------------------------------------------

// Held lists live at held/<uid>/<id>, outside blobs/, so nothing that reads or
// writes the live list can meet one.
func (s *s3Store) heldPrefix(uid string) string { return s.prefix + "held/" + uid + "/" }

// startFresh, crash-ordered: hold the old list, then setPhrase's own sequence
// (pointer, list, account record), then drop the old list's history. A crash
// after the first step leaves a spare copy of a list that is still live, which
// expires by itself. A crash before the last leaves old versions behind, and
// the sweep takes those when the held copy goes.
func (s *s3Store) startFresh(uid string, rec phraseRecord, blob []byte, ifMatch string, now time.Time) (string, error) {
	old, cur, found, err := s.getBlob(uid)
	if err != nil {
		return "", err
	}
	if !found {
		return "", errNoBlobToHold
	}
	if cur != ifMatch {
		return cur, errPhraseVaultConflict
	}
	id, _, err := newHeldID(now)
	if err != nil {
		return "", err
	}
	key := s.heldPrefix(uid) + id
	if err := s.putHeld(key, old); err != nil {
		return "", err
	}
	version, err := s.setPhrase(uid, rec, blob, ifMatch)
	if errors.Is(err, errPhraseVaultConflict) || errors.Is(err, errPhraseTaken) {
		// Refused, so the old list is still the live one. Any other error may
		// have come after the new list landed: keep the copy.
		_ = s.deleteVersions(key, false)
	}
	if err != nil {
		return version, err
	}
	if err := s.deleteVersions(s.blobKey(uid), true); err != nil {
		log.Printf("start fresh: old versions left for the sweep: %v", err)
	}
	if ids, err := s.heldIDs(uid); err == nil && len(ids) > heldBlobMax {
		for _, extra := range ids[heldBlobMax:] {
			_ = s.deleteVersions(s.heldPrefix(uid)+extra, false)
		}
	}
	return version, nil
}

func (s *s3Store) putHeld(key string, data []byte) error {
	res, err := s.c.do("PUT", key, nil, map[string]string{"Content-Type": "application/octet-stream"}, data)
	if err != nil {
		return err
	}
	if res.status != http.StatusOK {
		return fmt.Errorf("s3 put held list: HTTP %d: %s", res.status, truncate(res.body))
	}
	return nil
}

// heldIDs lists an account's held lists, newest first (the id starts with the
// expiry, and every copy is kept equally long).
func (s *s3Store) heldIDs(uid string) ([]string, error) {
	versions, err := s.listVersions(s.heldPrefix(uid))
	if err != nil {
		return nil, err
	}
	var ids []string
	for _, v := range versions {
		if id := strings.TrimPrefix(v.key, s.heldPrefix(uid)); !v.deleteMarker {
			ids = append(ids, id)
		}
	}
	sort.Sort(sort.Reverse(sort.StringSlice(ids)))
	return ids, nil
}

func (s *s3Store) heldBlobs(uid string, now time.Time) ([]heldBlob, error) {
	ids, err := s.heldIDs(uid)
	if err != nil {
		return nil, err
	}
	var out []heldBlob
	for _, id := range ids {
		exp, ok := heldExpiry(id)
		if !ok || exp <= now.Unix() {
			continue
		}
		res, err := s.c.do("GET", s.heldPrefix(uid)+id, nil, nil, nil)
		if err != nil {
			return nil, err
		}
		if res.status == http.StatusNotFound {
			continue // swept since the listing
		}
		if res.status != http.StatusOK {
			return nil, fmt.Errorf("s3 get held list: HTTP %d: %s", res.status, truncate(res.body))
		}
		out = append(out, heldBlob{ID: id, Data: res.body, ExpiresAt: exp, HeldAt: exp - int64(heldBlobKeep/time.Second)})
	}
	return out, nil
}

func (s *s3Store) purgeHeldBlobs(now time.Time) (int, error) {
	root := s.prefix + "held/"
	versions, err := s.listVersions(root)
	if err != nil {
		return 0, err
	}
	n := 0
	for _, v := range versions {
		uid, id, ok := strings.Cut(strings.TrimPrefix(v.key, root), "/")
		if !ok {
			continue
		}
		if exp, ok := heldExpiry(id); !ok || exp > now.Unix() {
			continue
		}
		// The live list's history first: it may still hold the old list, if
		// startFresh stopped before its last step. Only then the copy whose
		// name brings us back here.
		if err := s.deleteVersions(s.blobKey(uid), true); err != nil {
			return n, err
		}
		if err := s.deleteVersions(v.key, false); err != nil {
			return n, err
		}
		n++
	}
	return n, nil
}

// moveHeld hands an absorbed account's held lists to the survivor of a merge:
// copy, then delete, so a crash leaves one too many rather than none, and a
// retry overwrites the copy it already made.
func (s *s3Store) moveHeld(from, to string) error {
	ids, err := s.heldIDs(from)
	if err != nil {
		return err
	}
	for _, id := range ids {
		res, err := s.c.do("GET", s.heldPrefix(from)+id, nil, nil, nil)
		if err != nil {
			return err
		}
		if res.status != http.StatusOK {
			return fmt.Errorf("s3 get held list: HTTP %d: %s", res.status, truncate(res.body))
		}
		if err := s.putHeld(s.heldPrefix(to)+id, res.body); err != nil {
			return err
		}
		if err := s.deleteVersions(s.heldPrefix(from)+id, false); err != nil {
			return err
		}
	}
	return nil
}

// deleteVersions permanently deletes a key's versions, by version id so no
// delete marker is left: every one of them, or (keepLatest) all but the
// current one.
func (s *s3Store) deleteVersions(key string, keepLatest bool) error {
	versions, err := s.listVersions(key)
	if err != nil {
		return err
	}
	for _, v := range versions { // newest first within a key (listVersions)
		if v.key != key {
			continue
		}
		if keepLatest && !v.deleteMarker {
			keepLatest = false
			continue
		}
		res, err := s.c.do("DELETE", key, url.Values{"versionId": {v.versionID}}, nil, nil)
		if err != nil {
			return err
		}
		if res.status != http.StatusNoContent && res.status != http.StatusOK {
			return fmt.Errorf("s3 delete version: HTTP %d: %s", res.status, truncate(res.body))
		}
	}
	return nil
}
