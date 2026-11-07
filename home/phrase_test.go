package main

// 🤖 Phrase sign-in: the cross-language vectors (the Go half of
// test/phrase.vectors.json — the same bytes web/static/phrase.js derives),
// and the handlers end to end.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/pbkdf2"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

type phraseVectors struct {
	Version string `json:"version"`
	Entry   string `json:"entry"`
	KDF     struct {
		Salt       string `json:"salt"`
		Iterations int    `json:"iterations"`
	} `json:"kdf"`
	Sig struct {
		Purpose       string `json:"purpose"`
		RPID          string `json:"rp_id"`
		ChallengeB64u string `json:"challenge_b64u"`
	} `json:"sig"`
	DEKRaw string `json:"dek_raw"`
	Cases  []struct {
		Input      string `json:"input"`
		Canonical  string `json:"canonical"`
		LookupID   string `json:"lookup_id"`
		Pubkey     string `json:"pubkey"`
		Sig        string `json:"sig"`
		SigReg     string `json:"sig_register"`
		KEKCheck   string `json:"kek_check"`
		PhraseWrap string `json:"phrase_wrap"`
	} `json:"cases"`
}

func TestPhraseVectors(t *testing.T) {
	raw, err := os.ReadFile("test/phrase.vectors.json")
	if err != nil {
		t.Fatalf("read vectors: %v", err)
	}
	var v phraseVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("parse vectors: %v", err)
	}
	if v.Version != phraseVersion || v.KDF.Salt != phraseVersion || v.Entry != "phrase/v1" {
		t.Fatalf("vector version %q / salt %q / entry %q don't match the server's %q", v.Version, v.KDF.Salt, v.Entry, phraseVersion)
	}
	if len(v.Cases) == 0 {
		t.Fatal("no cases")
	}
	challenge, _ := base64.RawURLEncoding.DecodeString(v.Sig.ChallengeB64u)
	dekRaw, _ := base64.RawURLEncoding.DecodeString(v.DEKRaw)
	for _, c := range v.Cases {
		seed, err := pbkdf2.Key(sha256.New, c.Canonical, []byte(v.KDF.Salt), v.KDF.Iterations, 32)
		if err != nil {
			t.Fatal(err)
		}
		hk := func(info string) []byte {
			b, err := hkdf.Key(sha256.New, seed, nil, info, 32)
			if err != nil {
				t.Fatal(err)
			}
			return b
		}
		if got := b64uEnc(hk("eleven-phrase-lookup")); got != c.LookupID {
			t.Errorf("%q: lookup_id %s, want %s", c.Input, got, c.LookupID)
		}
		priv := ed25519.NewKeyFromSeed(hk("eleven-phrase-auth"))
		pub := priv.Public().(ed25519.PublicKey)
		if got := b64uEnc(pub); got != c.Pubkey {
			t.Errorf("%q: pubkey %s, want %s", c.Input, got, c.Pubkey)
		}
		msg := phraseAuthMsg(v.Sig.Purpose, challenge, v.Sig.RPID)
		if got := b64uEnc(ed25519.Sign(priv, msg)); got != c.Sig {
			t.Errorf("%q: sig %s, want %s", c.Input, got, c.Sig)
		}
		sig, _ := b64uExact(c.Sig, ed25519.SignatureSize)
		if !ed25519.Verify(pub, msg, sig) {
			t.Errorf("%q: the vector sig doesn't verify under phraseAuthMsg", c.Input)
		}
		// The register purpose: its own bytes, never interchangeable with login's.
		regMsg := phraseAuthMsg("register", challenge, v.Sig.RPID)
		if got := b64uEnc(ed25519.Sign(priv, regMsg)); got != c.SigReg {
			t.Errorf("%q: sig_register %s, want %s", c.Input, got, c.SigReg)
		}
		if ed25519.Verify(pub, regMsg, sig) {
			t.Errorf("%q: a login signature verified as a register", c.Input)
		}
		kek := hk("eleven-phrase-kek")
		h := sha256.New()
		h.Write([]byte("eleven-phrase-kek-check"))
		h.Write(kek)
		if got := b64uEnc(h.Sum(nil)[:16]); got != c.KEKCheck {
			t.Errorf("%q: kek_check %s, want %s", c.Input, got, c.KEKCheck)
		}
		// The keys-map wrap opens to the shared fixture DEK under this KEK.
		wrap, _ := base64.RawURLEncoding.DecodeString(c.PhraseWrap)
		block, _ := aes.NewCipher(kek)
		gcm, _ := cipher.NewGCM(block)
		pt, err := gcm.Open(nil, wrap[:12], wrap[12:], nil)
		if err != nil || string(pt) != string(dekRaw) {
			t.Errorf("%q: phrase_wrap didn't open to the fixture DEK (err %v)", c.Input, err)
		}
	}
}

// ---- handlers -----------------------------------------------------------------

type testPhrase struct {
	lookup string
	priv   ed25519.PrivateKey
}

// newTestPhrase stands in for a derived phrase: the server never derives
// anything, so a random lookup id + Ed25519 key exercise it fully (and skip
// the 600k-iteration stretch per test).
func newTestPhrase(t *testing.T) testPhrase {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	l := make([]byte, 32)
	if _, err := io.ReadFull(randReader{}, l); err != nil {
		t.Fatal(err)
	}
	return testPhrase{lookup: b64uEnc(l), priv: priv}
}

type randReader struct{}

func (randReader) Read(p []byte) (int, error) {
	tok, err := randToken()
	if err != nil {
		return 0, err
	}
	b, _ := base64.RawURLEncoding.DecodeString(tok)
	return copy(p, b), nil
}

func phrasePost(t *testing.T, url, token string, headers map[string]string, body any) (*http.Response, map[string]any) {
	t.Helper()
	b, _ := json.Marshal(body)
	h := map[string]string{"Content-Type": "application/json"}
	for k, v := range headers {
		h[k] = v
	}
	r := do(t, "POST", url, token, h, b)
	defer r.Body.Close()
	raw, _ := io.ReadAll(r.Body)
	out := map[string]any{"_raw": strings.TrimSpace(string(raw))}
	_ = json.Unmarshal(raw, &out)
	return r, out
}

func phraseBegin(t *testing.T, ts *httptest.Server, purpose string) (session string, challenge []byte) {
	t.Helper()
	r, out := phrasePost(t, ts.URL+"/api/phrase/begin", "", nil, map[string]string{"purpose": purpose})
	if r.StatusCode != 200 {
		t.Fatalf("begin %s: %d %v", purpose, r.StatusCode, out["_raw"])
	}
	c, _ := base64.RawURLEncoding.DecodeString(out["challenge"].(string))
	return out["session"].(string), c
}

func (p testPhrase) sign(purpose string, challenge []byte, rpID string) string {
	return b64uEnc(ed25519.Sign(p.priv, phraseAuthMsg(purpose, challenge, rpID)))
}

func (p testPhrase) pub() string { return b64uEnc(p.priv.Public().(ed25519.PublicKey)) }

func registerPhrase(t *testing.T, ts *httptest.Server, s *Server, token, proof string, p testPhrase, blob []byte, ifMatch string) (*http.Response, map[string]any) {
	t.Helper()
	sess, ch := phraseBegin(t, ts, "register")
	return phrasePost(t, ts.URL+"/api/phrase/register?session="+sess, token,
		map[string]string{"X-Ceremony-Proof": proof},
		map[string]string{
			"lookup_id": p.lookup, "pubkey": p.pub(), "sig": p.sign("register", ch, s.rpID),
			"version": phraseVersion, "blob": b64uEnc(blob), "if_match": ifMatch,
		})
}

func loginPhrase(t *testing.T, ts *httptest.Server, s *Server, p testPhrase) (*http.Response, map[string]any) {
	t.Helper()
	sess, ch := phraseBegin(t, ts, "login")
	return phrasePost(t, ts.URL+"/api/phrase/login?session="+sess, "", nil,
		map[string]string{"lookup_id": p.lookup, "sig": p.sign("login", ch, s.rpID)})
}

// seedVault gives a seeded user a first blob (version "1").
func seedVault(t *testing.T, s *Server, uid string) {
	t.Helper()
	if _, conflict, err := s.store.putBlob(uid, []byte("vault-v1"), "0"); err != nil || conflict {
		t.Fatalf("seed blob: %v %v", err, conflict)
	}
}

func TestPhraseRegisterAndLogin(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tok := seedUser(t, s)
	seedVault(t, s, uid)
	proof := s.keys.mintCeremonyProof(uid)
	p := newTestPhrase(t)

	r, out := registerPhrase(t, ts, s, tok, proof, p, []byte("vault-with-phrase"), "1")
	if r.StatusCode != 200 || out["version"] != "2" || r.Header.Get("ETag") != `"2"` {
		t.Fatalf("register: %d %v etag=%s", r.StatusCode, out, r.Header.Get("ETag"))
	}
	if data, v, _, _ := s.store.getBlob(uid); string(data) != "vault-with-phrase" || v != "2" {
		t.Fatalf("blob not written with the phrase: %q v%s", data, v)
	}
	rec, found, err := s.store.phraseFor(uid)
	if err != nil || !found || rec.LookupID != p.lookup || rec.Pubkey != p.pub() || rec.Version != phraseVersion {
		t.Fatalf("phraseFor: %+v found=%v err=%v", rec, found, err)
	}

	// The door: a token + proof for the SAME account, like every other door.
	r, out = loginPhrase(t, ts, s, p)
	if r.StatusCode != 200 {
		t.Fatalf("login: %d %v", r.StatusCode, out)
	}
	if got, ok := s.store.linkTokenUser(hashToken(out["token"].(string))); !ok || got != uid {
		t.Fatalf("login token names %q, want %q", got, uid)
	}
	if got, ok := s.keys.ceremonyUser(out["proof"].(string)); !ok || got != uid {
		t.Fatalf("login proof names %q, want %q", got, uid)
	}
	if out["created"] != false {
		t.Fatalf("created: %v", out["created"])
	}

	// The anchors listing carries the server's truth — one phrase row, no
	// lookup id — and the anchors DELETE refuses it (removal re-seals the vault).
	r = do(t, "GET", ts.URL+"/api/anchors", tok, nil, nil)
	var listing struct {
		Anchors []anchorEntry `json:"anchors"`
	}
	_ = json.NewDecoder(r.Body).Decode(&listing)
	r.Body.Close()
	var phraseRows []anchorEntry
	for _, a := range listing.Anchors {
		if a.Kind == "phrase" {
			phraseRows = append(phraseRows, a)
		}
	}
	if len(phraseRows) != 1 || phraseRows[0].ID != "phrase" || phraseRows[0].CreatedAt == 0 {
		t.Fatalf("anchors phrase rows: %+v", phraseRows)
	}
	r = do(t, "DELETE", ts.URL+"/api/anchors/phrase/phrase", "", map[string]string{"X-Ceremony-Proof": proof}, nil)
	if r.StatusCode != http.StatusBadRequest {
		t.Fatalf("DELETE /api/anchors/phrase: want 400, got %d", r.StatusCode)
	}
}

func TestPhraseLoginSameAnswerForUnknownAndWrong(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tok := seedUser(t, s)
	seedVault(t, s, uid)
	p := newTestPhrase(t)
	if r, out := registerPhrase(t, ts, s, tok, s.keys.mintCeremonyProof(uid), p, []byte("v"), "1"); r.StatusCode != 200 {
		t.Fatalf("register: %d %v", r.StatusCode, out)
	}

	// Wrong key for a real lookup id.
	wrong := newTestPhrase(t)
	wrong.lookup = p.lookup
	r1, out1 := loginPhrase(t, ts, s, wrong)
	// An unknown lookup id altogether.
	r2, out2 := loginPhrase(t, ts, s, newTestPhrase(t))
	if r1.StatusCode != 401 || r2.StatusCode != 401 || out1["_raw"] != out2["_raw"] || out1["_raw"] != phraseNotMatched {
		t.Fatalf("want identical 401s, got %d %q / %d %q", r1.StatusCode, out1["_raw"], r2.StatusCode, out2["_raw"])
	}

	// A signature for the wrong purpose, or the wrong host, never verifies.
	sess, ch := phraseBegin(t, ts, "login")
	for _, sig := range []string{p.sign("register", ch, s.rpID), p.sign("login", ch, "evil.example")} {
		if r, _ := phrasePost(t, ts.URL+"/api/phrase/login?session="+sess, "", nil,
			map[string]string{"lookup_id": p.lookup, "sig": sig}); r.StatusCode != 401 {
			t.Fatalf("cross-context signature: want 401, got %d", r.StatusCode)
		}
	}
	// A register session can't finish a login.
	rsess, rch := phraseBegin(t, ts, "register")
	if r, _ := phrasePost(t, ts.URL+"/api/phrase/login?session="+rsess, "", nil,
		map[string]string{"lookup_id": p.lookup, "sig": p.sign("login", rch, s.rpID)}); r.StatusCode != 400 {
		t.Fatalf("register session on login: want 400, got %d", r.StatusCode)
	}
}

func TestPhraseRegisterGates(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tok := seedUser(t, s)
	seedVault(t, s, uid)
	proof := s.keys.mintCeremonyProof(uid)
	p := newTestPhrase(t)

	// No proof: a link token alone never adds a way in.
	if r, _ := registerPhrase(t, ts, s, tok, "", p, []byte("v"), "1"); r.StatusCode != 401 {
		t.Fatalf("no proof: want 401, got %d", r.StatusCode)
	}
	// A proof but no token (the blob write needs the session that holds it).
	if r, _ := registerPhrase(t, ts, s, "", proof, p, []byte("v"), "1"); r.StatusCode != 401 {
		t.Fatalf("no token: want 401, got %d", r.StatusCode)
	}
	// A proof for a different account than the token's.
	other, _ := seedUser(t, s)
	if r, _ := registerPhrase(t, ts, s, tok, s.keys.mintCeremonyProof(other), p, []byte("v"), "1"); r.StatusCode != 403 {
		t.Fatalf("mismatched proof: want 403, got %d", r.StatusCode)
	}
	// If-Match "0" — no vault yet — is refused: phrases are made where spaces are open.
	if r, _ := registerPhrase(t, ts, s, tok, proof, p, []byte("v"), "0"); r.StatusCode != 400 {
		t.Fatalf("if_match 0: want 400, got %d", r.StatusCode)
	}
	// A stale version: 409 + the current ETag, and NOTHING changed.
	if r, _ := registerPhrase(t, ts, s, tok, proof, p, []byte("v"), "7"); r.StatusCode != 409 || r.Header.Get("ETag") != `"1"` {
		t.Fatalf("stale: want 409 ETag \"1\", got %d %s", r.StatusCode, r.Header.Get("ETag"))
	}
	if _, found, _ := s.store.phraseFor(uid); found {
		t.Fatal("a refused register left a phrase row behind")
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 401 {
		t.Fatalf("a refused register's phrase signs in: %d", r.StatusCode)
	}
	// A signature that doesn't match the claimed public key.
	sess, ch := phraseBegin(t, ts, "register")
	imposter := newTestPhrase(t)
	if r, _ := phrasePost(t, ts.URL+"/api/phrase/register?session="+sess, tok,
		map[string]string{"X-Ceremony-Proof": proof},
		map[string]string{"lookup_id": p.lookup, "pubkey": p.pub(), "sig": imposter.sign("register", ch, s.rpID),
			"version": phraseVersion, "blob": b64uEnc([]byte("v")), "if_match": "1"}); r.StatusCode != 400 {
		t.Fatalf("bad proof of possession: want 400, got %d", r.StatusCode)
	}
	// A wrong version string.
	sess, ch = phraseBegin(t, ts, "register")
	if r, _ := phrasePost(t, ts.URL+"/api/phrase/register?session="+sess, tok,
		map[string]string{"X-Ceremony-Proof": proof},
		map[string]string{"lookup_id": p.lookup, "pubkey": p.pub(), "sig": p.sign("register", ch, s.rpID),
			"version": "keymail-phrase-v1", "blob": b64uEnc([]byte("v")), "if_match": "1"}); r.StatusCode != 400 {
		t.Fatalf("foreign version: want 400, got %d", r.StatusCode)
	}
}

func TestPhraseTakenAndReplace(t *testing.T) {
	ts, s := newTestServer(t)
	a, atok := seedUser(t, s)
	b, btok := seedUser(t, s)
	seedVault(t, s, a)
	seedVault(t, s, b)
	p := newTestPhrase(t)
	if r, out := registerPhrase(t, ts, s, atok, s.keys.mintCeremonyProof(a), p, []byte("a2"), "1"); r.StatusCode != 200 {
		t.Fatalf("a register: %d %v", r.StatusCode, out)
	}
	// The same lookup id can't attach to a second account.
	if r, _ := registerPhrase(t, ts, s, btok, s.keys.mintCeremonyProof(b), p, []byte("b2"), "1"); r.StatusCode != 409 {
		t.Fatalf("taken: want 409, got %d", r.StatusCode)
	}
	if data, _, _, _ := s.store.getBlob(b); string(data) != "vault-v1" {
		t.Fatalf("a refused register wrote b's blob: %q", data)
	}
	// Replacing: the old phrase stops signing in; the new one works.
	q := newTestPhrase(t)
	if r, out := registerPhrase(t, ts, s, atok, s.keys.mintCeremonyProof(a), q, []byte("a3"), "2"); r.StatusCode != 200 || out["version"] != "3" {
		t.Fatalf("replace: %d %v", r.StatusCode, out)
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 401 {
		t.Fatalf("old phrase after replace: want 401, got %d", r.StatusCode)
	}
	if r, _ := loginPhrase(t, ts, s, q); r.StatusCode != 200 {
		t.Fatalf("new phrase after replace: want 200, got %d", r.StatusCode)
	}
	// Re-registering the SAME phrase on the same account is fine (idempotent).
	if r, out := registerPhrase(t, ts, s, atok, s.keys.mintCeremonyProof(a), q, []byte("a4"), "3"); r.StatusCode != 200 {
		t.Fatalf("same phrase again: %d %v", r.StatusCode, out)
	}
}

func TestPhraseRemoveAndLastMethod(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tok := seedUser(t, s) // one passkey
	seedVault(t, s, uid)
	proof := s.keys.mintCeremonyProof(uid)
	p := newTestPhrase(t)
	if r, out := registerPhrase(t, ts, s, tok, proof, p, []byte("v2"), "1"); r.StatusCode != 200 {
		t.Fatalf("register: %d %v", r.StatusCode, out)
	}
	// The phrase counts as a way in: the account's only passkey may now go
	// (a phrase-only account), and then the phrase itself may not.
	creds, _ := s.store.listCredentialMeta(uid)
	if deleted, last, err := s.store.deleteCredential(uid, creds[0].ID); err != nil || !deleted || last {
		t.Fatalf("drop the passkey beside a phrase: deleted=%v last=%v err=%v", deleted, last, err)
	}
	remove := func(token, proof string, ifMatch string) (*http.Response, map[string]any) {
		return phrasePost(t, ts.URL+"/api/phrase/remove", token, map[string]string{"X-Ceremony-Proof": proof},
			map[string]string{"blob": b64uEnc([]byte("no-phrase")), "if_match": ifMatch})
	}
	if r, _ := remove(tok, proof, "2"); r.StatusCode != 409 {
		t.Fatalf("remove the last way in: want 409, got %d", r.StatusCode)
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 200 {
		t.Fatalf("a phrase-only account signs in with its phrase: %d", r.StatusCode)
	}
	// With another way in back, removal works — gated like registering.
	if conflict, err := s.store.insertEmailAnchor(uid, "email-hash"); err != nil || conflict {
		t.Fatal(err)
	}
	if r, _ := remove(tok, "", "2"); r.StatusCode != 401 {
		t.Fatalf("remove without a proof: want 401, got %d", r.StatusCode)
	}
	if r, _ := remove(tok, proof, "9"); r.StatusCode != 409 {
		t.Fatalf("remove stale: want 409, got %d", r.StatusCode)
	}
	if r, out := remove(tok, proof, "2"); r.StatusCode != 200 || out["version"] != "3" {
		t.Fatalf("remove: %d %v", r.StatusCode, out)
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 401 {
		t.Fatalf("removed phrase still signs in: %d", r.StatusCode)
	}
	if r, _ := remove(tok, proof, "3"); r.StatusCode != 404 {
		t.Fatalf("remove again: want 404, got %d", r.StatusCode)
	}
}

func TestPhraseRateLimit(t *testing.T) {
	ts, s := newTestServer(t)
	p := newTestPhrase(t)
	sess, ch := phraseBegin(t, ts, "login")
	got429 := false
	for i := 0; i < 12; i++ {
		r, _ := phrasePost(t, ts.URL+"/api/phrase/login?session="+sess, "", map[string]string{"X-Forwarded-For": "203.0.113.9"},
			map[string]string{"lookup_id": p.lookup, "sig": p.sign("login", ch, s.rpID)})
		if r.StatusCode == 429 {
			got429 = true
			if i < 10 {
				t.Fatalf("limited after only %d tries", i)
			}
			break
		}
	}
	if !got429 {
		t.Fatal("never rate limited")
	}
	// Another client's bucket is untouched — and a client can't pick its
	// bucket by prepending its own X-Forwarded-For entry.
	r, _ := phrasePost(t, ts.URL+"/api/phrase/login?session="+sess, "", map[string]string{"X-Forwarded-For": "198.51.100.7"},
		map[string]string{"lookup_id": p.lookup, "sig": p.sign("login", ch, s.rpID)})
	if r.StatusCode != 401 {
		t.Fatalf("other client: want 401, got %d", r.StatusCode)
	}
	r, _ = phrasePost(t, ts.URL+"/api/phrase/login?session="+sess, "", map[string]string{"X-Forwarded-For": "198.51.100.99, 203.0.113.9"},
		map[string]string{"lookup_id": p.lookup, "sig": p.sign("login", ch, s.rpID)})
	if r.StatusCode != 429 {
		t.Fatalf("spoofed leading XFF escaped the bucket: %d", r.StatusCode)
	}
}

func TestPhraseMergeRetiresAbsorbed(t *testing.T) {
	ts, s := newTestServer(t)
	a, _ := seedUser(t, s)
	b, _ := seedUser(t, s)
	seedVault(t, s, a)
	p := newTestPhrase(t)
	// b's phrase, registered straight in the store (b's vault must be empty
	// for a merge, so register then drop the blob).
	if _, conflict, err := s.store.putBlob(b, []byte("x"), "0"); err != nil || conflict {
		t.Fatal(err)
	}
	if _, err := s.store.setPhrase(b, phraseRecord{LookupID: p.lookup, Pubkey: p.pub(), Version: phraseVersion}, []byte("y"), "1"); err != nil {
		t.Fatal(err)
	}
	if err := s.store.deleteBlob(b); err != nil {
		t.Fatal(err)
	}
	if _, err := s.store.mergeAccounts(a, b); err != nil {
		t.Fatal(err)
	}
	if r, _ := loginPhrase(t, ts, s, p); r.StatusCode != 401 {
		t.Fatalf("absorbed account's phrase still signs in after a merge: %d", r.StatusCode)
	}
	if _, found, _ := s.store.phraseFor(a); found {
		t.Fatal("the survivor gained the absorbed phrase")
	}
}
