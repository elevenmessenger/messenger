package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// 🤖 testStartFresh is Start fresh's part of the vaultStore contract, run
// against every backend by testVaultStore.
func testStartFresh(t *testing.T, newStore func(t *testing.T) vaultStore) {
	now := time.Now()
	rec := func(id string) phraseRecord {
		return phraseRecord{LookupID: id, Pubkey: "pub-" + id, Version: phraseVersion, CreatedAt: 1}
	}
	put := func(t *testing.T, st vaultStore, uid, data, ifMatch string) string {
		t.Helper()
		v, conflict, err := st.putBlob(uid, []byte(data), ifMatch)
		if err != nil || conflict {
			t.Fatalf("putBlob: %v conflict=%v", err, conflict)
		}
		return v
	}
	held := func(t *testing.T, st vaultStore, uid string, at time.Time) []heldBlob {
		t.Helper()
		h, err := st.heldBlobs(uid, at)
		if err != nil {
			t.Fatalf("heldBlobs: %v", err)
		}
		return h
	}

	t.Run("StartFresh", func(t *testing.T) {
		st := newStore(t)
		if err := st.createUser("u1"); err != nil {
			t.Fatal(err)
		}
		if _, err := st.startFresh("u1", rec("a"), []byte("new"), "1", now); !errors.Is(err, errNoBlobToHold) {
			t.Fatalf("no list: want errNoBlobToHold, got %v", err)
		}
		v1 := put(t, st, "u1", "old-1", "0")
		v2 := put(t, st, "u1", "old-2", v1)

		// A refusal changes nothing: same list, no phrase, nothing held.
		if cur, err := st.startFresh("u1", rec("a"), []byte("new"), v1, now); !errors.Is(err, errPhraseVaultConflict) || cur != v2 {
			t.Fatalf("stale: want conflict at %q, got %q %v", v2, cur, err)
		}
		if err := st.createUser("u2"); err != nil {
			t.Fatal(err)
		}
		if _, err := st.setPhrase("u2", rec("taken"), []byte("u2"), put(t, st, "u2", "u2", "0")); err != nil {
			t.Fatal(err)
		}
		if _, err := st.startFresh("u1", rec("taken"), []byte("new"), v2, now); !errors.Is(err, errPhraseTaken) {
			t.Fatalf("taken: %v", err)
		}
		if data, cur, _, _ := st.getBlob("u1"); string(data) != "old-2" || cur != v2 {
			t.Fatalf("a refusal changed the list: %q at %q", data, cur)
		}
		if _, found, _ := st.phraseFor("u1"); found {
			t.Fatal("a refusal left a phrase")
		}
		if h := held(t, st, "u1", now); len(h) != 0 {
			t.Fatalf("a refusal held a list: %+v", h)
		}

		v3, err := st.startFresh("u1", rec("a"), []byte("new"), v2, now)
		if err != nil {
			t.Fatalf("startFresh: %v", err)
		}
		if data, cur, _, _ := st.getBlob("u1"); string(data) != "new" || cur != v3 {
			t.Fatalf("live list: %q at %q", data, cur)
		}
		if uid, _, found, _ := st.phraseUser("a"); !found || uid != "u1" {
			t.Fatal("the new phrase doesn't sign in")
		}
		// The held copy is the only copy of the old list.
		if vs, err := st.listBlobVersions("u1"); err != nil || len(vs) != 1 || vs[0] != v3 {
			t.Fatalf("history after starting fresh: %v %v", vs, err)
		}
		h := held(t, st, "u1", now)
		if len(h) != 1 || string(h[0].Data) != "old-2" || h[0].HeldAt != now.Unix() || h[0].ExpiresAt != now.Add(heldBlobKeep).Unix() {
			t.Fatalf("held: %+v", h)
		}
		if h := held(t, st, "u2", now); len(h) != 0 {
			t.Fatal("another account can see it")
		}
		// Ordinary saves carry on from the new list and leave the copy alone.
		put(t, st, "u1", "new-2", v3)

		// Kept to the last second of the 30 days, then gone: first from reads,
		// then from the store.
		if h := held(t, st, "u1", now.Add(heldBlobKeep-time.Second)); len(h) != 1 {
			t.Fatal("gone before its 30 days")
		}
		if n, err := st.purgeHeldBlobs(now.Add(heldBlobKeep - time.Second)); err != nil || n != 0 {
			t.Fatalf("early sweep: %d %v", n, err)
		}
		if h := held(t, st, "u1", now.Add(heldBlobKeep)); len(h) != 0 {
			t.Fatal("still readable past its 30 days")
		}
		if n, err := st.purgeHeldBlobs(now.Add(heldBlobKeep)); err != nil || n != 1 {
			t.Fatalf("sweep: %d %v", n, err)
		}
		if h := held(t, st, "u1", now); len(h) != 0 {
			t.Fatal("the sweep left the bytes")
		}
		if data, _, _, _ := st.getBlob("u1"); string(data) != "new-2" {
			t.Fatalf("the sweep touched the live list: %q", data)
		}
	})

	t.Run("StartFreshCap", func(t *testing.T) {
		st := newStore(t)
		if err := st.createUser("u1"); err != nil {
			t.Fatal(err)
		}
		v := put(t, st, "u1", "list-0", "0")
		for i := 1; i <= heldBlobMax+1; i++ {
			var err error
			at := now.Add(time.Duration(i) * time.Second)
			if v, err = st.startFresh("u1", rec(fmt.Sprint("p", i)), []byte(fmt.Sprint("list-", i)), v, at); err != nil {
				t.Fatal(err)
			}
		}
		h := held(t, st, "u1", now)
		if len(h) != heldBlobMax || string(h[0].Data) != fmt.Sprint("list-", heldBlobMax) || string(h[heldBlobMax-1].Data) != "list-1" {
			t.Fatalf("cap: %d kept, %+v", len(h), h)
		}
	})

	// Combining accounts deletes the absorbed list, but not one it had set
	// aside: that keeps its 30 days, on the surviving account.
	t.Run("StartFreshMerge", func(t *testing.T) {
		st := newStore(t)
		for _, u := range []string{"keep", "gone"} {
			if err := st.createUser(u); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := st.startFresh("gone", rec("g"), []byte("new"), put(t, st, "gone", "old", "0"), now); err != nil {
			t.Fatal(err)
		}
		if err := st.deleteBlob("gone"); err != nil {
			t.Fatal(err)
		}
		if _, err := st.mergeAccounts("keep", "gone"); err != nil {
			t.Fatal(err)
		}
		if h := held(t, st, "gone", now); len(h) != 0 {
			t.Fatal("still on the absorbed account")
		}
		h := held(t, st, "keep", now)
		if len(h) != 1 || string(h[0].Data) != "old" || h[0].ExpiresAt != now.Add(heldBlobKeep).Unix() {
			t.Fatalf("not carried over: %+v", h)
		}
	})
}

func TestStartFreshEndpoint(t *testing.T) {
	ts, s := newTestServer(t)
	s.phraseLimiter = newRateLimiter(100, 1) // more tries than one client gets
	uid, tok := seedUser(t, s)
	p := newTestPhrase(t)
	fresh := func(token, proof, ifMatch string) (*http.Response, map[string]any) {
		sess, ch := phraseBegin(t, ts, "register")
		return phrasePost(t, ts.URL+"/api/phrase/fresh?session="+sess, token,
			map[string]string{"X-Ceremony-Proof": proof},
			map[string]string{
				"lookup_id": p.lookup, "pubkey": p.pub(), "sig": p.sign("register", ch, s.rpID),
				"version": phraseVersion, "blob": b64uEnc([]byte("new list")), "if_match": ifMatch,
			})
	}
	proof := s.keys.mintCeremonyProof(uid)
	if r, _ := fresh(tok, proof, "1"); r.StatusCode != http.StatusNotFound {
		t.Fatalf("no list yet: %d", r.StatusCode)
	}
	seedVault(t, s, uid)

	// The same gates as making a phrase: proof AND this account's own token,
	// and never a first list.
	otherUID, otherTok := seedUser(t, s)
	for name, c := range map[string]struct {
		token, proof, ifMatch string
		want                  int
	}{
		"no proof":          {tok, "", "1", http.StatusUnauthorized},
		"no token":          {"", proof, "1", http.StatusUnauthorized},
		"another's token":   {otherTok, proof, "1", http.StatusForbidden},
		"another's proof":   {tok, s.keys.mintCeremonyProof(otherUID), "1", http.StatusForbidden},
		"create-only write": {tok, proof, "0", http.StatusBadRequest},
		"stale":             {tok, proof, "7", http.StatusConflict},
	} {
		if r, out := fresh(c.token, c.proof, c.ifMatch); r.StatusCode != c.want {
			t.Errorf("%s: want %d, got %d %v", name, c.want, r.StatusCode, out["_raw"])
		}
	}
	if h := getHeld(t, ts, tok); len(h) != 0 {
		t.Fatalf("a refusal held a list: %+v", h)
	}

	r, out := fresh(tok, proof, "1")
	if r.StatusCode != 200 || r.Header.Get("ETag") != `"2"` {
		t.Fatalf("fresh: %d %v", r.StatusCode, out)
	}
	h := getHeld(t, ts, tok)
	if len(h) != 1 || h[0].Blob != base64.RawURLEncoding.EncodeToString([]byte("vault-v1")) || h[0].ExpiresAt-h[0].HeldAt != 30*24*60*60 {
		t.Fatalf("held: %+v", h)
	}
	if h := getHeld(t, ts, otherTok); len(h) != 0 {
		t.Fatal("another account can read it")
	}
	if r := do(t, "GET", ts.URL+"/api/blob/held", "", nil, nil); r.StatusCode != http.StatusUnauthorized {
		t.Fatalf("held without a token: %d", r.StatusCode)
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 200 {
		t.Fatalf("the new phrase doesn't sign in: %d", r.StatusCode)
	}

	// "I've lost my phrase": the new one replaces it, and the old one is over.
	lost := p
	p = newTestPhrase(t)
	if r, out := fresh(tok, s.keys.mintCeremonyProof(uid), "2"); r.StatusCode != 200 {
		t.Fatalf("fresh with a lost phrase: %d %v", r.StatusCode, out)
	}
	if r, _ := loginPhrase(t, ts, s, lost); r.StatusCode == 200 {
		t.Fatal("the lost phrase still signs in")
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 200 {
		t.Fatalf("its replacement doesn't sign in: %d", r.StatusCode)
	}
	if h := getHeld(t, ts, tok); len(h) != 2 {
		t.Fatalf("held after a second fresh start: %d", len(h))
	}
}

type heldRow struct {
	ID        string `json:"id"`
	HeldAt    int64  `json:"held_at"`
	ExpiresAt int64  `json:"expires_at"`
	Blob      string `json:"blob"`
}

func getHeld(t *testing.T, ts *httptest.Server, token string) []heldRow {
	t.Helper()
	r := do(t, "GET", ts.URL+"/api/blob/held", token, nil, nil)
	defer r.Body.Close()
	var out struct {
		Held []heldRow `json:"held"`
	}
	if r.StatusCode != 200 || json.NewDecoder(r.Body).Decode(&out) != nil || out.Held == nil {
		t.Fatalf("held: %d", r.StatusCode)
	}
	return out.Held
}
